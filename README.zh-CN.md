<p align="center">
  <img src="docs/AppIcon.png" width="128" height="128" alt="Hodor App Icon" />
</p>

# Hodor

[English](README.md) | 简体中文

> **"Hold the door"** — 专为 Apple Silicon macOS 打造的轻量级、零轮询、故障安全（fail-safe）合盖防休眠工具。

Hodor 可以让你的 MacBook 在**不外接显示器**的情况下合盖保持运行，同时通过严格的事务性安全机制，确保设备不会因为崩溃、重启、低电量或过热而被永久卡死在 `SleepDisabled=1` 状态。

## 核心特性

- **零轮询、纯事件驱动 LaunchDaemon**：原生运行在 `CFRunLoop` + IOKit 事件回调上（`IOPMrootDomain` 合盖通知、`IORegisterForSystemPower`、`IOPSNotificationCreateRunLoopSource`、`ProcessInfo.thermalState`），空闲时无定时器轮询，CPU 占用接近 0。
- **先落盘、后改策略的事务安全**：在修改系统级 `pmset -a disablesleep` 之前，先原子写入并 `fsync` 恢复记录（包含原始 `SleepDisabled` 值与当前启动会话 `kern.bootsessionuuid`），并维护备份文件 `state.json.bak`。
- **重启自动复位**：每次启动都会核对 `kern.bootsessionuuid`。若设备已重启，Hodor 会自动恢复原始 `SleepDisabled` 设置并将配置重置为关闭，防止电脑放进背包后意外持续唤醒发热。
- **低电量与高温双保险**：
  - 电量降至 `≤ 15%`（可自定义）时自动释放防休眠并触发合盖休眠；充电恢复至 `≥ 20%` 或接通电源后自动解除保护锁存。
  - 当 macOS 报告 `.serious` 或 `.critical` 高温压力时自动释放防休眠，待恢复 `.nominal` 后解除锁存。
- **外接显示器感知**：仅在确认无外接显示器时，合盖才主动执行 `pmset displaysleepnow` 关闭内屏；已连接外接显示器或拓扑未知时保持克制不干预。
- **定时与拔电自动关闭模式**：支持 `--for 30m|1h|2h`（基于挂钟截止时间，支持系统校时与唤醒重对账）以及 `--until-unplug`（拔掉电源自动关闭）。
- **原生 SwiftUI 菜单栏应用（`Hodor.app`）+ 免 `sudo` CLI**：通过双向 XPC（`com.hodor.daemon.xpc`）实时推送状态，支持 App 内一键安装、升级、修复与安全卸载守护进程，管理员用户日常控制无需重复输入 `sudo`。
- **Fail-Closed 安全卸载**：单事务提权卸载——先恢复并二次校验系统 `SleepDisabled`，独占守护进程锁，卸载 LaunchDaemon 并在校验通过后才删除文件；如果在密码框点取消，不会产生任何副作用。

## 运行环境

- Apple Silicon Mac（`arm64`）
- macOS 14.0 及以上（Sonoma / Sequoia）
- 从源码构建：Swift 6+ / Xcode Command Line Tools（`xcode-select --install`）

## 快速安装（Release ZIP）

1. 前往 [Releases](https://github.com/ctrlshiftaltdel/Hodor/releases) 下载 `Hodor-1.0.4-arm64.zip` 并解压——压缩包内仅包含纯净的 `Hodor.app`。
2. 将 `Hodor.app` 拖入 `/Applications/`（必须移入应用程序目录，否则 macOS App Translocation 会将其隔离在临时路径并禁止安装守护进程）。
3. **首次打开（ad-hoc 签名应用 Gatekeeper 放行）**：
   - **方式 A — 图形界面（macOS 14 Sonoma）**：右键点击 `/Applications/Hodor.app` → **打开** → 在弹窗中再次点击 **打开**。
   - **方式 B — 图形界面（macOS 15 Sequoia）**：双击打开 `/Applications/Hodor.app`（系统会拦截），随后前往 **系统设置 → 隐私与安全性**，在底部安全性区域找到 Hodor 并点击 **仍要打开**。
   - **方式 C — 终端一键放行（macOS 14 & 15 通用）**：
     ```bash
     xattr -dr com.apple.quarantine /Applications/Hodor.app
     open /Applications/Hodor.app
     ```
4. 点击顶部菜单栏的 Hodor 图标，点击 **Install Daemon…** 并通过 Touch ID 或管理员密码授权，即可自动完成 `com.hodor.daemon` 安装、启动与连接。

### App 内守护进程管理

- **安装**：未安装守护进程时，在菜单栏弹窗中直接点击 **Install Daemon…**。
- **升级**：下载新版并覆盖 `/Applications/Hodor.app` 后重新打开，弹窗顶部会自动显示 **Upgrade Daemon…** 横幅，点击即可无缝原地升级。
- **修复**：若守护进程意外停止或安装不完整，可点击 **Repair & Start Daemon…**（或在 **Settings & Protection → Repair Daemon…** 中触发）。
- **安全卸载**：展开 **Settings & Protection** 点击 **Uninstall Daemon…**。整个过程仅需一次管理员授权；取消授权不会修改任何系统状态。确认后将自动恢复并校验系统休眠策略、卸载 LaunchDaemon、清理支持文件并取消开机自启。

## 项目架构

```text
Hodor/
├─ Sources/
│  ├─ HodorCore/       # 纯函数 Reconciler、ReconcileExecutor、版本比较与安装状态判定
│  ├─ HodorSystem/     # DaemonRunner、StateStore、PmsetClient、BinaryIdentity、
│  │                   # PrivilegedHelperRunner、DaemonInstallationInspector、XPCServer/Client
│  ├─ hodor/           # CLI 与 LaunchDaemon 入口
│  └─ HodorApp/        # 原生 SwiftUI 菜单栏应用（Hodor.app）
├─ Tests/
│  ├─ HodorCoreTests/  # 状态机对账、快照兼容与安装状态单元测试
│  └─ HodorSystemTests/# 系统适配、文件锁、存储容错、二进制校验与提权执行测试
├─ Support/
│  ├─ AppIcon.icns     # 多分辨率 macOS 应用图标（16×16 至 512×512@2x）
│  ├─ Info.plist       # App Bundle 元数据
│  ├─ build-app.sh     # Release 编译、版本校验与 CLI/Daemon + Hodor.app ad-hoc 签名
│  └─ release.sh       # 纯净 Release ZIP 打包与双引擎/签名校验门禁
└─ docs/
   ├─ AppIcon.png      # iOS 27 风格高清应用图标预览
   └─ DESIGN.md        # 技术设计与分阶段架构说明
```

## 构建、测试与打包

运行全部 Swift Testing 单元测试：

```bash
swift test --disable-sandbox --cache-path .build/cache --config-path .build/config --security-path .build/security
```

编译并对 CLI/Daemon 与 `Hodor.app` 进行 ad-hoc 签名：

```bash
./Support/build-app.sh
```

打包并校验纯净 Release ZIP（`dist/Hodor-1.0.4-arm64.zip`，仅含 `Hodor.app`，零 `.DS_Store` / `__MACOSX` 残留）：

```bash
./Support/release.sh
```

## 命令行（CLI）用法

守护进程运行后（通过 `Hodor.app` 或 `sudo .build/release/hodor install` 安装），管理员用户可直接免 `sudo` 控制：

```bash
hodor status                                     # 查看守护进程版本与实时硬件状态
hodor on                                         # 开启合盖防休眠
hodor on --for 2h                                # 保持 2 小时后自动关闭
hodor on --until-unplug                          # 保持直到拔掉外接电源
hodor off                                        # 关闭并恢复原始 SleepDisabled 设置
hodor config --low-battery 15 --recovery-battery 20
hodor probe                                      # 查看原始 IOKit / 电源 / 温度探针数据
```

紧急恢复与卸载（需要 `sudo`）：

```bash
sudo hodor restore                               # 恢复 SleepDisabled 并重置配置（在线或离线均可用）
sudo hodor uninstall                             # 校验 SleepDisabled、卸载守护进程并清理全部文件
```

### 运行日志

Hodor 仅通过苹果原生统一日志（`OSLog`，`subsystem == "com.hodor.daemon"`）输出日志，不在磁盘生成文本日志文件，由 macOS `logd` 自动轮转清理：

```bash
log show --predicate 'subsystem == "com.hodor.daemon"' --last 15m --style compact
```

## 开源协议

MIT
