# Hodor 技术设计方案与分阶段演进路线

> **Hodor** ("hold the door") —— 面向 Apple Silicon macOS 的轻量级、零轮询、跨用户、异常自愈型合盖防休眠管理工具。
>
> 本方案综合了原始 IOKit LaunchDaemon 构想、GPT-6.3-Astra 工程安全审核以及 Claude Opus 5.5 底层复审的定案结论。

---

## 1. 核心设计原则

1. **守护进程常驻，防休眠默认关闭**：将 LaunchDaemon 进程生命周期与防休眠开关状态彻底解耦。
2. **先落盘，再改系统**：修改具有持久化副作用的系统级 `pmset -a disablesleep` 之前，必须先原子写入并 `fsync` 恢复记录（含 `originalDisableSleep` 与 `kern.boottime`）。
3. **对账模型（Reconciliation）驱动**：所有事件（合盖/开盖、电源/电量变化、系统唤醒、配置变更、崩溃重启）统一汇入纯函数 `reconcile(Inputs, PersistedState) -> [Action]`，天然幂等、100% 可单元测试。
4. **重启默认归零**：启动时比对 `kern.boottime`，检测到机器已重启则自动恢复原始电源配置并将期望状态归零，防止合盖放包发烫。
5. **低电量优先安全网**：由于 `SleepDisabled=1` 会拦截所有睡眠路径（含系统 `pmset sleepnow`），必须在 daemon 内建事件驱动低电量保护（`≤ 15%` 解除防休眠 → 回读确认 `SleepDisabled == 0` → 合盖时执行 `pmset sleepnow`；`≥ 20%` 或接通外部电源解除滞回锁定）。
6. **外接显示器宁漏勿误**：合盖时仅在确认「无外接显示器」时调用 `pmset displaysleepnow`（用于触发锁屏/关屏）；存在外接显示器或拓扑未知（`unknown`）时绝不调用，避免误熄外接屏破坏 Clamshell Mode。
7. **零轮询事件驱动**：全部基于 IOKit / IOPS / `DispatchSource` 挂入主 `CFRunLoopRun()`，空闲时 CPU 占用与唤醒次数趋近于 0。

---

## 2. 架构与底层机制定案

### 2.1 底层接口选型与安全边界

| 能力 | 选型 | 关键细节与安全约束 |
|---|---|---|
| 防休眠开关 | `/usr/bin/pmset -a disablesleep 1/0` | 异步串行执行 + 超时保护（如 5s）+ 检查 `terminationStatus == 0` + 回读 `pmset -g` 确认 `SleepDisabled` 实际值 |
| 合盖/开盖监听 | `IOServiceAddInterestNotification(IOPMrootDomain, kIOGeneralInterest)` | 监听 `kIOPMMessageClamshellStateChange`（`0xE0034100`），解析 `kClamshellStateBit` (`1<<0`) 与 `kClamshellSleepBit` (`1<<1`)；同时支持读取 `AppleClamshellState` / `AppleClamshellCausesSleep` 作为初始/唤醒同步 |
| 系统睡眠/唤醒 | `IORegisterForSystemPower` | 收到 `kIOMessageCanSystemSleep` / `kIOMessageSystemWillSleep` **必须调用 `IOAllowPowerChange`**（避免 30s 睡眠延迟）；收到 `kIOMessageSystemHasPoweredOn` 触发全量对账 |
| 电量与供电监听 | `IOPSNotificationCreateRunLoopSource` + `IOPSCopyPowerSourcesInfo` | 挂载到主 `CFRunLoop`（入口调用 `CFRunLoopRun()` 而非仅 `dispatchMain()`），读取 `CurrentCapacity / MaxCapacity` 与 `Power Source State` |
| 外接显示器探测 | `kClamshellSleepBit` / `AppleClamshellCausesSleep` → IOKit `DCPAVServiceProxy` (`Location == "External"`) → `unknown` | root LaunchDaemon 无 WindowServer 连接，不依赖 CoreGraphics；无法判断时保守返回 `unknown` |
| 锁屏/息屏 | `pmset displaysleepnow` | 仅在 `wantEnabled && lid == .closed && lidChanged && display == .noExternal` 时触发 |
| 开盖亮屏 | 默认依赖 Apple Silicon 硬件原生亮屏 | Phase 1 实测锁屏场景；若确需软件兜底，再引入复用 `assertionID` 的 `IOPMAssertionDeclareUserActivity` |
| 日志与诊断 | `OSLog` (`Logger(subsystem: "com.hodor.daemon", ...)`) | 替代 stdout 文件重定向，避免块缓冲丢日志和日志无限增长 |
| 持久化与安全路径 | 二进制：`/Library/PrivilegedHelperTools/com.hodor.daemon` (`root:wheel 0755`)<br>状态/配置：`/Library/Application Support/Hodor/` (`root:wheel 0755`，文件 `0644` 原子写 + `fsync`) | 避开 `/usr/local/bin`（防非 root 篡改引发本地提权） |

### 2.2 核心对账模型（Reconciler）

输入状态 `Inputs`：
- `lid: LidState`（`.open` / `.closed` / `.unknown`）
- `lidChanged: Bool`
- `power: PowerSnapshot`（`onAC: Bool`、`percent: Int?`）
- `display: DisplayPresence`（`.noExternal` / `.hasExternal` / `.unknown`）
- `sleepDisabledActual: Bool?`（当前系统实际 `SleepDisabled` 值）
- `currentBootTime: Int64`（`kern.boottime` 秒级时间戳）

持久化状态 `PersistedState`：
- `enabled: Bool`（用户期望开关）
- `originalDisableSleep: Bool?`（Hodor 接管前的原始系统值）
- `ownedByHodor: Bool`（当前是否由 Hodor 持有 `disablesleep` 修改权）
- `lowBatteryLatched: Bool`（低电量滞回锁）
- `bootTime: Int64?`（上次启用时的 `kern.boottime`）
- `deadline: Date?`（Phase 2 限时模式到期时间）

输出动作 `[Action]`：
- `.persist(PersistedState)`（必须在 `.setSleepDisabled(true)` 之前落盘）
- `.setSleepDisabled(Bool)`
- `.displaySleepNow`
- `.systemSleepNow`（执行器保证顺序：`disablesleep -> original` → 回读确认 `0` → `pmset sleepnow`）

---

## 3. 分阶段落地路线

### Phase 1：最小原型（MVP）—— 零残留安全闭环 + 核心功能
- **目标**：用最少代码跑通核心功能 + 全部 P0 安全保证 + 低电量保护 + 外接显示器防误伤 + 单元测试。
- **工程结构（SwiftPM，macOS 14+）**：
  ```text
  Hodor/
  ├─ docs/DESIGN.md
  ├─ Package.swift                  // HodorCore (lib) + HodorSystem (lib) + hodor (exe)
  ├─ Sources/
  │  ├─ HodorCore/
  │  │  ├─ Model.swift              // LidState, PowerSnapshot, DisplayPresence, PersistedState, Config
  │  │  └─ Reconciler.swift         // 纯函数对账引擎（无副作用，100% 可单测）
  │  ├─ HodorSystem/
  │  │  ├─ SystemInfo.swift         // kern.boottime, OSLog
  │  │  ├─ StateStore.swift         // 原子写 + fsync，管理 config.json & state.json
  │  │  ├─ PmsetClient.swift        // 异步/超时 Process 执行 + 退出码校验 + SleepDisabled 回读
  │  │  ├─ ClamshellMonitor.swift   // IOPMrootDomain 合盖消息 + IORegisterForSystemPower
  │  │  ├─ PowerSourceMonitor.swift // IOPSNotificationCreateRunLoopSource 电池/供电监听
  │  │  ├─ DisplayProbe.swift       // AppleClamshellCausesSleep -> IOKit DCP -> unknown
  │  │  └─ DaemonRunner.swift       // 主 RunLoop 编排 + 信号处理 (SIGTERM/SIGINT/SIGHUP)
  │  └─ hodor/
  │     └─ main.swift               // 子命令: daemon | on | off | status | restore | probe | install | uninstall
  ├─ Tests/HodorCoreTests/
  │  └─ ReconcilerTests.swift       // 覆盖正常开关、低电量滞回、重启归零、外接屏、原始配置保留等表驱动测试
  └─ Support/
     ├─ com.hodor.daemon.plist      // RunAtLoad=true, KeepAlive=true, ProcessType=Standard
     └─ build-sign.sh               // swift build -c release && codesign -s - --options runtime
  ```
- **CLI 控制流（Phase 1）**：
  - `sudo hodor on` / `sudo hodor off`：原子写 `config.json` 并向常驻 daemon 发 `SIGHUP` 触发即时对账。
  - `hodor status`：无需 `sudo`，读取当前配置/状态与 `pmset -g` 实际值。
  - `hodor probe`：无需 `sudo` 的只读硬件探针，直接打印当前盖子状态、电源/电量、外接显示器探测结果、`SleepDisabled`、`boottime`，方便快速完成真机实测表。
  - `sudo hodor restore`：紧急恢复原始 `disablesleep` 配置并清理状态。
  - `sudo hodor install` / `sudo hodor uninstall`：安装到 `/Library/PrivilegedHelperTools/com.hodor.daemon` 与 `/Library/LaunchDaemons/com.hodor.daemon.plist`，卸载按「恢复 → 回读确认 → `bootout` → 删除文件」严格执行。

### Phase 2：常驻 Daemon + XPC + 限时模式 + 散热保护
- `plist` 增加 `MachServices`，Daemon 启动 `NSXPCListener`，双向 XPC 支持多用户状态广播。
- 客户端鉴权：`effectiveUserIdentifier` 属于 `admin` 组 + `setCodeSigningRequirement`（切换为 Apple Development 证书签名，稳定 Team ID）。
- `hodor` CLI 切换为 XPC 客户端，管理员用户日常操作免 `sudo`。
- **限时模式**：支持 `30m / 1h / 2h / until-unplug`，墙钟时间持久化 + 一次性 `DispatchSourceTimer` + 唤醒重校验。
- **散热保护**：监听 `ProcessInfo.thermalState`，达到 `.serious` / `.critical` 时自动解除防休眠。

### Phase 3：Hodor.app 菜单栏应用 + SMAppService + 安全卸载
- 使用 Xcode 工程（引用本地 SwiftPM `HodorCore`），`LSUIElement = YES`，SwiftUI `MenuBarExtra`。
- 使用 `SMAppService.daemon(plistName:)` 注册内嵌签名 Helper，妥善处理 `.requiresApproval` 与 `openSystemSettingsLoginItems()`，并自动迁移 Phase 1/2 手写 plist。
- 安全卸载：XPC `prepareUninstall()` 恢复并回读确认 → `SMAppService.unregister()` → 提示删除 App；同时 daemon 监听自身 bundle 路径（防直接拖入废纸篓导致残留）。

---

## 4. Phase 1 真机实测验证清单

| # | 实测项 | 预期 / 验证重点 | 状态 |
|---|---|---|---|
| 1 | `hodor probe` 读取硬件状态 | 准确输出 `lid`、`power`、`display`、`SleepDisabled`、`boottime` | 待测 |
| 2 | `SleepDisabled=1` 下 `AppleClamshellCausesSleep` 行为 | 确认接/拔外接显示器时该属性是否仍准确反映桌面模式 | 待测 |
| 3 | Apple Silicon 合盖内屏硬件关闭与锁屏行为 | 确认不接外接屏合盖时内屏关闭、是否触发锁屏 | 待测 |
| 4 | 接外接显示器合盖 | 外接屏不熄灭，正常 Clamshell Mode | 待测 |
| 5 | `kill -9` daemon 后自愈 | `launchd` 自动拉起并按配置对账；off 时 `SleepDisabled == 0` | 待测 |
| 6 | 开启状态下重启 | 开机 `boottime` 变化，自动恢复 `SleepDisabled == 0` 且配置重置 off | 待测 |
| 7 | 低电量保护（`≤15%` 解除 / `≥20%` 滞回） | 单元测试 + DEBUG `--simulate-battery` 演练通过 | 待测 |
| 8 | 空闲 CPU 占用 | Activity Monitor 空闲 CPU 0%、几乎零唤醒 | 待测 |
