# Hodor

> **"Hold the door"** — A lightweight, zero-polling, fail-safe lid-closed sleep manager for Apple Silicon macOS.

Hodor lets your MacBook stay awake when the lid is closed — even without an external display — while enforcing strict transactional safety guarantees so your machine is never left silently stuck with `SleepDisabled=1` after a crash, reboot, low battery, or thermal event.

## Features

- **Zero-polling, event-driven LaunchDaemon**: Runs natively on `CFRunLoop` + IOKit (`IOPMrootDomain` clamshell notifications, `IORegisterForSystemPower`, `IOPSNotificationCreateRunLoopSource`, `ProcessInfo.thermalState`) with near-zero idle CPU usage.
- **Transactional "persist before mutate" safety**: Before modifying system-wide `pmset -a disablesleep`, Hodor atomically writes and `fsync`s a recovery record (including the original `SleepDisabled` value and current `kern.bootsessionuuid`) with backup recovery.
- **Reboot auto-reset**: On startup, Hodor compares `kern.bootsessionuuid` against the recorded session. If the Mac rebooted, it automatically restores the original `SleepDisabled` value and resets config to `off` so a laptop never wakes up stuck in a bag.
- **Low-battery & thermal safety net**:
  - Automatically releases the hold and puts a lid-closed Mac to sleep when battery drops to `≤ 15%` (configurable, with hysteresis recovery at `≥ 20%` or AC reconnect).
  - Automatically releases the hold when macOS reports `.serious` or `.critical` thermal pressure (recovers at `.nominal`).
- **External display awareness**: Only invokes `pmset displaysleepnow` on lid close when confirmed there is no external display attached; stays hands-off when an external display is connected or topology is unknown.
- **Timed & auto-off modes**: Supports `--for 30m|1h|2h` (wall-clock deadlines with clock-change and wake re-reconciliation) and `--until-unplug`.
- **Native SwiftUI menu bar app (`Hodor.app`) + sudo-free CLI**: Communicates with the privileged LaunchDaemon over bidirectional XPC (`com.hodor.daemon.xpc`) with real-time status push and admin-group authorization.
- **Fail-closed safe uninstall**: Enters maintenance mode, restores and verifies `SleepDisabled` against the original setting, acquires the exclusive daemon lock, unloads the LaunchDaemon, and removes installed files only after verification succeeds.

## Requirements

- Apple Silicon Mac (`arm64`)
- macOS 14.0+
- Swift 6+ / Xcode Command Line Tools (`xcode-select --install`)

## Architecture

```text
Hodor/
├─ Sources/
│  ├─ HodorCore/       # Pure, side-effect-free Reconciler & transactional ReconcileExecutor
│  ├─ HodorSystem/     # DaemonRunner, StateStore (atomic + fsync + flock), PmsetClient,
│  │                   # ClamshellMonitor, PowerSourceMonitor, DisplayProbe, XPCServer/Client
│  ├─ hodor/           # CLI & LaunchDaemon entrypoint
│  └─ HodorApp/        # Native SwiftUI MenuBarExtra app (Hodor.app)
├─ Tests/
│  ├─ HodorCoreTests/  # Pure reconciliation & multi-cycle fault-injection tests
│  └─ HodorSystemTests/# System adapter, lock, storage & daemon transaction tests
├─ Support/
│  └─ build-app.sh     # Release build & ad-hoc signing for CLI/daemon + Hodor.app
└─ docs/
   └─ DESIGN.md        # Technical design & phased architecture notes
```

## Build & Test

Run the full Swift Testing suite (33 tests across `HodorCoreTests` and `HodorSystemTests`):

```bash
swift test
```

Build and ad-hoc sign both the CLI/daemon binary and `Hodor.app`:

```bash
./Support/build-app.sh
```

Build outputs:
- CLI / LaunchDaemon: `.build/release/hodor`
- Menu Bar App: `.build/release/Hodor.app`

## Install & Usage

### 1. Install the LaunchDaemon

```bash
sudo .build/release/hodor install
```

This installs:
- `/Library/PrivilegedHelperTools/com.hodor.daemon` (`root:wheel`, `0755`)
- `/Library/LaunchDaemons/com.hodor.daemon.plist` (`root:wheel`, `0644`)
- `/usr/local/bin/hodor` (convenience symlink if safe)
- `/Library/Application Support/Hodor/` (atomic state & config store)

### 2. Launch the Menu Bar App

```bash
open .build/release/Hodor.app
```

*(Optional: copy `.build/release/Hodor.app` to `/Applications/` and add it to System Settings → General → Login Items to start at login.)*

### 3. CLI Commands

Once the daemon is running, admin users can control Hodor without `sudo`:

```bash
hodor status                                     # Show live daemon & hardware status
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

Hodor logs via unified Apple `OSLog` (`subsystem == "com.hodor.daemon"`):

```bash
log show --predicate 'subsystem == "com.hodor.daemon"' --last 15m
```

## License

MIT
