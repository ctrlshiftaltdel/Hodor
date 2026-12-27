<p align="center">
  <img src="docs/AppIcon.png" width="128" height="128" alt="Hodor App Icon" />
</p>

# Hodor

English | [简体中文](README.zh-CN.md)

> **"Hold the door"** — A lightweight, zero-polling, fail-safe lid-closed sleep manager for Apple Silicon macOS.

Hodor lets your MacBook stay awake when the lid is closed — even without an external display — while enforcing strict transactional safety guarantees so your machine is never left silently stuck with `SleepDisabled=1` after a crash, reboot, low battery, or thermal event.

## Features

- **Zero-polling, event-driven LaunchDaemon**: Runs natively on `CFRunLoop` + IOKit (`IOPMrootDomain` clamshell notifications, `IORegisterForSystemPower`, `IOPSNotificationCreateRunLoopSource`, `ProcessInfo.thermalState`) with near-zero idle CPU usage.
- **Transactional "persist before mutate" safety**: Before modifying system-wide `pmset -a disablesleep`, Hodor atomically writes and `fsync`s a recovery record (including the original `SleepDisabled` value and current `kern.bootsessionuuid`) with backup recovery (`state.json.bak`).
- **Reboot auto-reset**: On startup, Hodor compares `kern.bootsessionuuid` against the recorded session. If the Mac rebooted, it automatically restores the original `SleepDisabled` value and resets config to `off` so a laptop never wakes up stuck in a bag.
- **Low-battery & thermal safety net**:
  - Automatically releases the hold and puts a lid-closed Mac to sleep when battery drops to `≤ 15%` (configurable, with hysteresis recovery at `≥ 20%` or AC reconnect).
  - Automatically releases the hold when macOS reports `.serious` or `.critical` thermal pressure (recovers at `.nominal`).
- **External display awareness**: Only invokes `pmset displaysleepnow` on lid close when confirmed there is no external display attached; stays hands-off when an external display is connected or topology is unknown.
- **Timed & auto-off modes**: Supports `--for 30m|1h|2h` (wall-clock deadlines with clock-change and wake re-reconciliation) and `--until-unplug`.
- **Native SwiftUI menu bar app (`Hodor.app`) + sudo-free CLI**: Communicates with the privileged LaunchDaemon over bidirectional XPC (`com.hodor.daemon.xpc`) with real-time status push, aligned telemetry grid, full-row settings disclosure, in-app daemon install/upgrade/repair/uninstall, and admin-group authorization.
- **Fail-closed safe uninstall**: Single-transaction privileged uninstall that restores and verifies `SleepDisabled` against the original setting, acquires the exclusive daemon lock, unloads the LaunchDaemon, and removes installed files only after verification succeeds (cancelling the password prompt makes zero changes).

## Requirements

- Apple Silicon Mac (`arm64`)
- macOS 14.0+ (Sonoma / Sequoia)
- Building from source: Swift 6+ / Xcode Command Line Tools (`xcode-select --install`)

## Quick Install (Release ZIP)

1. Download `Hodor-1.0.4-arm64.zip` from [Releases](https://github.com/ctrlshiftaltdel/Hodor/releases) and unzip it — the archive contains only `Hodor.app`.
2. Move `Hodor.app` into `/Applications/` (required so macOS App Translocation does not sandbox the app in a temporary folder).
3. **First launch (Gatekeeper for ad-hoc signed builds)**:
   - **Option A — Graphical (macOS 14 Sonoma)**: Right-click `/Applications/Hodor.app` → **Open** → click **Open** in the dialog.
   - **Option B — Graphical (macOS 15 Sequoia)**: Double-click `/Applications/Hodor.app` (macOS will block it), then open **System Settings → Privacy & Security**, scroll to the Security section, and click **Open Anyway** next to Hodor.
   - **Option C — Terminal (macOS 14 & 15)**:
     ```bash
     xattr -dr com.apple.quarantine /Applications/Hodor.app
     open /Applications/Hodor.app
     ```
4. Click the Hodor menu bar icon and click **Install Daemon…** — authenticate with Touch ID or your administrator password. Hodor installs `com.hodor.daemon`, starts the LaunchDaemon, and connects automatically.

### In-App Daemon Management

- **Install**: Click **Install Daemon…** from the popover when no daemon is installed.
- **Upgrade**: Replace `/Applications/Hodor.app` with a newer release and open it — an **Upgrade Daemon…** banner appears automatically at the top of the popover for one-click in-place upgrade.
- **Repair**: If the daemon is stopped or partially installed, click **Repair & Start Daemon…** (or **Settings & Protection → Repair Daemon…**).
- **Safe Uninstall**: Open **Settings & Protection → Uninstall Daemon…**. Hodor requests a single administrator authorization; cancelling the password prompt makes zero changes. On confirmation, the helper restores and verifies `SleepDisabled`, unloads and removes the LaunchDaemon and support files, and unregisters Launch at Login.

## Architecture

```text
Hodor/
├─ Sources/
│  ├─ HodorCore/       # Pure Reconciler, ReconcileExecutor, Version, DaemonInstallationEvaluator
│  ├─ HodorSystem/     # DaemonRunner, StateStore, PmsetClient, BinaryIdentity,
│  │                   # PrivilegedHelperRunner, DaemonInstallationInspector, XPCServer/Client
│  ├─ hodor/           # CLI & LaunchDaemon entrypoint
│  └─ HodorApp/        # Native SwiftUI MenuBarExtra app (Hodor.app)
├─ Tests/
│  ├─ HodorCoreTests/  # Pure reconciliation, snapshot compatibility & installation state tests
│  └─ HodorSystemTests/# System adapter, lock, storage, BinaryIdentity & privileged runner tests
├─ Support/
│  ├─ AppIcon.icns     # Multi-resolution macOS app icon (16×16 to 512×512@2x)
│  ├─ Info.plist       # App bundle metadata
│  ├─ build-app.sh     # Release build, version check & ad-hoc signing for CLI/daemon + Hodor.app
│  └─ release.sh       # Pure Release ZIP packager with dual-engine verification gate
└─ docs/
   ├─ AppIcon.png      # High-resolution iOS 27 style app icon preview
   └─ DESIGN.md        # Technical design & phased architecture notes
```

## Build, Test & Release

Run the full Swift Testing suite:

```bash
swift test --disable-sandbox --cache-path .build/cache --config-path .build/config --security-path .build/security
```

Build and ad-hoc sign both the CLI/daemon binary and `Hodor.app`:

```bash
./Support/build-app.sh
```

Build and verify a clean Release ZIP (`dist/Hodor-1.0.4-arm64.zip`, containing only `Hodor.app` with zero `.DS_Store` / `__MACOSX` metadata):

```bash
./Support/release.sh
```

## CLI Usage

Once the daemon is running (installed via `Hodor.app` or `sudo .build/release/hodor install`), admin users can control Hodor without `sudo`:

```bash
hodor status                                     # Show live daemon version & hardware status
hodor on                                         # Keep awake with lid closed
hodor on --for 2h                                # Hold for 2 hours
hodor on --until-unplug                          # Hold until AC power is unplugged
hodor off                                        # Disable and restore original SleepDisabled
hodor config --low-battery 15 --recovery-battery 20
hodor probe                                      # Inspect raw IOKit/power/thermal telemetry
```

Emergency recovery & uninstall (requires `sudo`):

```bash
sudo hodor restore                               # Restore SleepDisabled & reset config (online or offline)
sudo hodor uninstall                             # Verify SleepDisabled, unload daemon & remove all files
```

### Logs

Hodor writes logs exclusively via Apple Unified Logging (`OSLog`, `subsystem == "com.hodor.daemon"`) with no plain-text log files on disk; macOS `logd` automatically rotates and cleans up entries:

```bash
log show --predicate 'subsystem == "com.hodor.daemon"' --last 15m --style compact
```

## License

MIT
