import Darwin
import Foundation
import HodorCore
import HodorSystem

@main
struct HodorCLI {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first else {
            printUsage()
            exit(0)
        }

        let rest = Array(args.dropFirst())
        switch command {
        case "daemon":
            runDaemon(args: rest)
        case "on":
            handleOn(args: rest)
        case "off":
            handleOff()
        case "status":
            printStatus()
        case "config":
            handleConfig(args: rest)
        case "probe":
            printProbe()
        case "restore":
            emergencyRestore()
        case "install":
            installDaemon()
        case "uninstall":
            uninstallDaemon()
        case "-h", "--help", "help":
            printUsage()
        default:
            fputs("Unknown command: \(command)\n\n", stderr)
            printUsage()
            exit(2)
        }
    }

    private static func runDaemon(args: [String]) -> Never {
        requireRoot(for: "hodor daemon")

        var simulatedPower: PowerSnapshot?
        #if DEBUG
        if let idx = args.firstIndex(of: "--simulate-battery"), idx + 1 < args.count {
            let raw = args[idx + 1]
            let parts = raw.split(separator: ":")
            if let first = parts.first, let pct = Int(first) {
                let onAC = parts.count > 1 ? (parts[1] == "ac") : false
                simulatedPower = PowerSnapshot(onAC: onAC, percent: max(0, min(100, pct)), isValid: true)
            }
        }
        #endif

        let runner = DaemonRunner(simulatedPower: simulatedPower)
        withExtendedLifetime(runner) {
            runner.run()
        }
    }

    private static func handleOn(args: [String]) {
        var durationSeconds: Double = 0
        var untilUnplug = false

        var i = 0
        while i < args.count {
            switch args[i] {
            case "--for":
                guard i + 1 < args.count, let secs = DurationParser.parse(args[i + 1]) else {
                    fputs("Error: invalid duration for --for (valid range: 1s..7d, examples: 30m, 1h, 2h)\n", stderr)
                    exit(2)
                }
                durationSeconds = secs
                i += 2
            case "--until-unplug":
                untilUnplug = true
                i += 1
            default:
                fputs("Unknown option for `hodor on`: \(args[i])\n", stderr)
                exit(2)
            }
        }

        // Single-writer discipline (P1-R3-07): all live hold mutations go exclusively through daemon XPC.
        do {
            let (ok, errMsg) = try XPCClient().setEnabled(true, durationSeconds: durationSeconds, untilUnplug: untilUnplug)
            if ok {
                let actual = PmsetClient().readSleepDisabled().map { $0 ? "1" : "0" } ?? "unknown"
                var suffix = ""
                if durationSeconds > 0 {
                    suffix += ", for \(DurationParser.format(durationSeconds))"
                }
                if untilUnplug {
                    suffix += ", until AC unplugged"
                }
                print("Hodor enabled via XPC (SleepDisabled=\(actual)\(suffix)).")
            } else {
                fputs("Error: \(errMsg ?? "XPC rejected request")\n", stderr)
                exit(1)
            }
        } catch {
            fputs("Error: Hodor daemon XPC unavailable (\(error)). Ensure the daemon is installed and running (`sudo hodor install`).\n", stderr)
            exit(1)
        }
    }

    private static func handleOff() {
        // Single-writer discipline (P1-R3-07): all live hold mutations go exclusively through daemon XPC.
        do {
            let (ok, errMsg) = try XPCClient().setEnabled(false)
            if ok {
                let actual = PmsetClient().readSleepDisabled().map { $0 ? "1" : "0" } ?? "unknown"
                print("Hodor disabled via XPC (SleepDisabled=\(actual)).")
            } else {
                fputs("Error: \(errMsg ?? "XPC rejected request")\n", stderr)
                exit(1)
            }
        } catch {
            fputs("Error: Hodor daemon XPC unavailable (\(error)). If the daemon is stopped, run `sudo hodor restore`.\n", stderr)
            exit(1)
        }
    }

    private static func printStatus() {
        if let snap = try? XPCClient().getStatus() {
            print("Daemon:             running (pid \(snap.daemonPID), XPC connected)")
            print("Desired Enabled:    \(snap.desiredEnabled ? "on" : "off")")
            print("Owned By Hodor:     \(snap.ownedByHodor ? "yes" : "no")")
            print("SleepDisabled:      \(snap.sleepDisabledActual.map { $0 ? "1 (disabled)" : "0 (normal)" } ?? "unknown")")
            print("Original Setting:   \(snap.originalDisableSleep.map { $0 ? "1" : "0" } ?? "-")")
            print("Lid / Display:      \(snap.lid.rawValue) / \(snap.display.rawValue)")
            let powerStr = snap.power.isValid
                ? "\(snap.power.onAC ? "AC" : "Battery") (\(snap.power.percent.map { "\($0)%" } ?? "?"))"
                : "Unavailable"
            print("Power / Thermal:    \(powerStr) / \(snap.thermal.rawValue)")
            print("Low-Battery Latch:  \(snap.lowBatteryLatched ? "ACTIVE" : "inactive") (<= \(snap.lowBatteryThreshold)% / recover >= \(snap.recoveryBatteryThreshold)%)")
            print("Thermal Latch:      \(snap.thermalLatched ? "ACTIVE" : "inactive")")
            if snap.maintenanceMode {
                print("Maintenance Mode:   ACTIVE (uninstall prepared)")
            }
            if snap.recoveryRequired {
                print("Recovery Required:  YES (run `sudo hodor restore`)")
            }
            if snap.pendingRestore {
                print("Pending Restore:    YES (retrying automatically)")
            }
            if snap.pendingConfigReset {
                print("Pending Reset:      YES (retrying config reset)")
            }
            if snap.pendingEmergencySleep {
                print("Pending Sleep:      YES (retrying emergency sleep)")
            }
            if let deadline = snap.deadline {
                let remaining = max(0, deadline.timeIntervalSinceNow)
                print("Timer Remaining:    \(DurationParser.format(remaining))")
            }
            if snap.untilUnplug {
                print("Auto-Off Mode:      until AC unplugged")
            }
            if let err = snap.lastError {
                print("Last Error:         \(err)")
            }
            return
        }

        let store = StateStore()
        let config = store.loadConfig()
        let state = store.loadState()
        let actual = PmsetClient().readSleepDisabled()
        let daemonRunning = store.isDaemonLockHeld()

        print("Daemon:             \(daemonRunning ? "running (XPC unavailable)" : "stopped")")
        print("Desired Enabled:    \(config.enabled ? "on" : "off")")
        print("Owned By Hodor:     \(state.ownedByHodor ? "yes" : "no")")
        print("SleepDisabled:      \(actual.map { $0 ? "1 (disabled)" : "0 (normal)" } ?? "unknown")")
        print("Original Setting:   \(state.originalDisableSleep.map { $0 ? "1" : "0" } ?? "-")")
        print("Low-Battery Latch:  \(state.lowBatteryLatched ? "ACTIVE" : "inactive") (<= \(config.lowBatteryThreshold)% / recover >= \(config.recoveryBatteryThreshold)%)")
        print("Thermal Latch:      \(state.thermalLatched ? "ACTIVE" : "inactive")")
        if state.recoveryRequired {
            print("Recovery Required:  YES (run `sudo hodor restore`)")
        }
        if state.pendingRestoreTarget != nil {
            print("Pending Restore:    YES")
        }
        if state.pendingConfigReset {
            print("Pending Reset:      YES")
        }
        if state.pendingEmergencySleep {
            print("Pending Sleep:      YES")
        }
        if let err = state.lastError {
            print("Last Error:         \(err)")
        }
    }

    private static func handleConfig(args: [String]) {
        var low: Int?
        var recovery: Int?
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--low-battery":
                guard i + 1 < args.count, let v = Int(args[i + 1]) else {
                    fputs("Error: invalid integer for --low-battery\n", stderr)
                    exit(2)
                }
                low = v
                i += 2
            case "--recovery-battery":
                guard i + 1 < args.count, let v = Int(args[i + 1]) else {
                    fputs("Error: invalid integer for --recovery-battery\n", stderr)
                    exit(2)
                }
                recovery = v
                i += 2
            default:
                fputs("Unknown option for `hodor config`: \(args[i])\n", stderr)
                exit(2)
            }
        }

        // P2-R4-05: For partial threshold updates, require a live status read so the unspecified threshold
        // is never silently overwritten with a hardcoded default.
        let currentSnap: HodorStatusSnapshot?
        if low == nil || recovery == nil {
            do {
                currentSnap = try XPCClient().getStatus()
            } catch {
                fputs("Error: cannot read current thresholds via XPC (\(error)); specify both --low-battery and --recovery-battery or ensure daemon is running.\n", stderr)
                exit(1)
            }
        } else {
            currentSnap = nil
        }
        let finalLow = low ?? currentSnap!.lowBatteryThreshold
        guard finalLow >= 5, finalLow <= 50 else {
            fputs("Error: --low-battery must be between 5 and 50\n", stderr)
            exit(2)
        }
        let finalRecovery = recovery ?? currentSnap!.recoveryBatteryThreshold
        guard finalRecovery >= finalLow + 3, finalRecovery <= 80 else {
            fputs("Error: --recovery-battery must be between \(finalLow + 3) and 80\n", stderr)
            exit(2)
        }

        do {
            let (ok, errMsg) = try XPCClient().setBatteryThresholds(low: finalLow, recovery: finalRecovery)
            if ok {
                print("Updated battery protection thresholds via XPC (<= \(finalLow)% / recover >= \(finalRecovery)%).")
            } else {
                fputs("Error: \(errMsg ?? "XPC rejected config update")\n", stderr)
                exit(1)
            }
        } catch {
            fputs("Error: XPC unavailable (\(error)). Ensure daemon is running (`sudo hodor install`).\n", stderr)
            exit(1)
        }
    }

    private static func printProbe() {
        let lid = ClamshellMonitor.readCurrentLidState()
        let power = PowerSourceMonitor.readCurrentSnapshot()
        let display = DisplayProbe.detect()
        let causesSleep = DisplayProbe.readClamshellCausesSleep()
        let thermal = SystemInfo.currentThermalLevel()
        let actual = PmsetClient().readSleepDisabled()
        let bootID = SystemInfo.currentBootSessionID()

        print("Lid State:                  \(lid.rawValue)")
        print("Power Source:               \(power.isValid ? (power.onAC ? "AC" : "Battery") : "Invalid/Unavailable")")
        print("Battery Percent:            \(power.percent.map { "\($0)%" } ?? "unknown")")
        print("Thermal State:              \(thermal.rawValue)")
        print("Display Probe:              \(display.rawValue)")
        print("AppleClamshellCausesSleep:  \(causesSleep.map(String.init) ?? "nil")")
        print("SleepDisabled (IOKit/pmset):\(actual.map { " \($0 ? "1" : "0")" } ?? " unknown")")
        print("Boot Session ID:            \(bootID ?? "unavailable")")
    }

    private static func emergencyRestore() {
        requireRoot(for: "hodor restore")
        let store = StateStore()

        // Hold exclusive daemon.lock for the ENTIRE offline restore (P1-09);
        // if another process holds it, route through XPC so there is only ONE writer.
        do {
            let restoredTarget: Bool = try store.withExclusiveOfflineLock {
                let pmset = PmsetClient()
                var state = store.loadState()
                let target = state.pendingRestoreTarget ?? state.originalDisableSleep ?? false

                state.pendingRestoreTarget = target
                state.pendingConfigReset = true
                state.manualRecoveryInProgress = true
                state.pendingEmergencySleep = false
                state.updatedAt = Date()
                var postCommitErrors: [String] = []
                defer {
                    if !postCommitErrors.isEmpty {
                        fputs("Warning: offline restore durability sync reported errors: \(postCommitErrors.joined(separator: "; "))\n", stderr)
                    }
                }
                do {
                    try store.saveState(state)
                } catch {
                    if (error as? PostCommitError)?.isPostCommitFailure == true {
                        postCommitErrors.append("intent sync warning: \(error.localizedDescription)")
                    } else {
                        throw error
                    }
                }

                try pmset.setSleepDisabled(target)

                var cfg = store.loadConfig()
                cfg.enabled = false
                cfg.deadline = nil
                cfg.untilUnplug = false
                cfg.sessionBootID = nil
                cfg.updatedAt = Date()
                do {
                    try store.saveConfig(cfg)
                } catch {
                    if (error as? PostCommitError)?.isPostCommitFailure == true {
                        postCommitErrors.append("config sync warning: \(error.localizedDescription)")
                    } else {
                        throw error
                    }
                }

                // P1-R4-07 & P2-R5-03: Preserve active protection hysteresis across offline manual restore,
                // re-evaluating release conditions against live telemetry (fail-closed if unavailable).
                let livePower = PowerSourceMonitor.readCurrentSnapshot()
                let liveThermal = SystemInfo.currentThermalLevel()
                let preservedLowBatt: Bool = {
                    guard state.lowBatteryLatched else { return false }
                    guard livePower.isValid else { return true }
                    let recoveredByAC = livePower.onAC
                    let recoveredByPct = (livePower.percent ?? -1) >= cfg.recoveryBatteryThreshold
                    return !(recoveredByAC || recoveredByPct)
                }()
                let preservedThermal: Bool = {
                    guard state.thermalLatched else { return false }
                    return liveThermal != .nominal
                }()
                do {
                    try store.saveState(PersistedState(
                        lowBatteryLatched: preservedLowBatt,
                        thermalLatched: preservedThermal,
                        updatedAt: Date()
                    ))
                } catch {
                    if (error as? PostCommitError)?.isPostCommitFailure == true {
                        postCommitErrors.append("cleanup sync warning: \(error.localizedDescription)")
                    } else {
                        throw error
                    }
                }
                return target
            }
            print("Restored SleepDisabled=\(restoredTarget ? 1 : 0) offline and reset Hodor config to off.")
        } catch StateStoreError.daemonLockBusy {
            do {
                let (ok, errMsg) = try XPCClient().restoreAndReset()
                if ok {
                    let actual = PmsetClient().readSleepDisabled().map { $0 ? "1" : "0" } ?? "unknown"
                    print("Restored SleepDisabled=\(actual) via live daemon and reset Hodor config to off.")
                } else {
                    fputs("Error: daemon restore failed: \(errMsg ?? "unknown error")\n", stderr)
                    exit(1)
                }
            } catch {
                fputs("Error: daemon lock is busy and XPC failed (\(error)); bootout daemon first or retry.\n", stderr)
                exit(1)
            }
        } catch {
            fputs("Error: offline restore failed: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    /// Transactional daemon installation with strict pre-flight backup & verified rollback (P1-R3-08).
    private static func installDaemon() {
        requireRoot(for: "hodor install")
        let selfPath = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
        let fm = FileManager.default

        let helperDir = URL(fileURLWithPath: HodorConstants.binaryInstallPath).deletingLastPathComponent().path
        let backupBinaryPath = "\(helperDir)/.com.hodor.daemon.bak.\(getpid())"
        var previousPlistData: Data?
        var hasBinaryBackup = false
        var installedNewBinary = false
        var installedNewPlist = false
        var createdSymlink = false
        var createdSupportDir = false
        var createdInitialConfig = false
        let store = StateStore()

        // Pre-flight 1: inspect, read, AND validate structure of existing plist (P1-R3-08, P2-R4-02).
        var plistStat = stat()
        if lstat(HodorConstants.plistInstallPath, &plistStat) == 0 {
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: HodorConstants.plistInstallPath))
                _ = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
                previousPlistData = data
            } catch {
                fputs("Error: existing plist is unreadable or malformed (\(error.localizedDescription)); aborting install.\n", stderr)
                exit(1)
            }
        } else if errno != ENOENT {
            fputs("Error: cannot inspect existing plist (\(String(cString: strerror(errno)))); aborting install.\n", stderr)
            exit(1)
        }

        // Pre-flight 2: ensure helper directory exists and back up existing binary (abort if backup fails, P1-R3-08).
        do {
            if !fm.fileExists(atPath: helperDir) {
                try fm.createDirectory(atPath: helperDir, withIntermediateDirectories: true)
            }
            try fm.setAttributes([.posixPermissions: 0o755, .ownerAccountID: 0, .groupOwnerAccountID: 0], ofItemAtPath: helperDir)
        } catch {
            fputs("Error: cannot prepare \(helperDir): \(error.localizedDescription)\n", stderr)
            exit(1)
        }

        var binStat = stat()
        if lstat(HodorConstants.binaryInstallPath, &binStat) == 0 {
            let bakCode = runTool("/usr/bin/install", [
                "-m", "755", "-o", "root", "-g", "wheel",
                HodorConstants.binaryInstallPath, backupBinaryPath
            ])
            guard bakCode == 0 else {
                fputs("Error: failed to back up existing binary before install (exit \(bakCode)); aborting without changes.\n", stderr)
                exit(1)
            }
            hasBinaryBackup = true
        } else if errno != ENOENT {
            fputs("Error: cannot inspect existing binary (\(String(cString: strerror(errno)))); aborting install.\n", stderr)
            exit(1)
        }

        func rollbackPreviousInstall() {
            var rollbackClean = true
            if hasBinaryBackup {
                let restoreCode = runTool("/usr/bin/install", [
                    "-m", "755", "-o", "root", "-g", "wheel",
                    backupBinaryPath, HodorConstants.binaryInstallPath
                ])
                if restoreCode == 0 {
                    try? fm.removeItem(atPath: backupBinaryPath)
                    hasBinaryBackup = false
                } else {
                    rollbackClean = false
                    fputs("Warning: rollback failed to restore binary (exit \(restoreCode)); backup retained at \(backupBinaryPath).\n", stderr)
                }
            } else if installedNewBinary {
                do {
                    try fm.removeItem(atPath: HodorConstants.binaryInstallPath)
                } catch {
                    rollbackClean = false
                    fputs("Warning: rollback failed to remove newly installed binary: \(error.localizedDescription)\n", stderr)
                }
            }

            if createdSymlink {
                do {
                    try removeConvenienceSymlinkIfOurs()
                } catch {
                    rollbackClean = false
                    fputs("Warning: rollback failed to remove convenience symlink: \(error.localizedDescription)\n", stderr)
                }
            }

            if let prev = previousPlistData {
                do {
                    try prev.write(to: URL(fileURLWithPath: HodorConstants.plistInstallPath), options: .atomic)
                    try fm.setAttributes([
                        .posixPermissions: 0o644,
                        .ownerAccountID: 0,
                        .groupOwnerAccountID: 0,
                    ], ofItemAtPath: HodorConstants.plistInstallPath)
                    let reBoot = runTool("/bin/launchctl", ["bootstrap", "system", HodorConstants.plistInstallPath])
                    if reBoot != 0 {
                        rollbackClean = false
                        fputs("Warning: rollback restored plist but re-bootstrap failed (exit \(reBoot)).\n", stderr)
                    }
                } catch {
                    rollbackClean = false
                    fputs("Warning: rollback failed to restore previous plist: \(error.localizedDescription)\n", stderr)
                }
            } else if installedNewPlist {
                do {
                    try fm.removeItem(atPath: HodorConstants.plistInstallPath)
                } catch {
                    rollbackClean = false
                    fputs("Warning: rollback failed to remove newly installed plist: \(error.localizedDescription)\n", stderr)
                }
            }

            // P2-R4-02: Clean up freshly created config & support directory on failed fresh install.
            if createdInitialConfig {
                do {
                    try removeItemIfPresent(atPath: store.configURL.path)
                } catch {
                    rollbackClean = false
                    fputs("Warning: rollback failed to remove initial config.json: \(error.localizedDescription)\n", stderr)
                }
            }
            if createdSupportDir {
                do {
                    try removeItemIfPresent(atPath: store.directoryURL.path)
                } catch {
                    rollbackClean = false
                    fputs("Warning: rollback failed to remove newly created support directory: \(error.localizedDescription)\n", stderr)
                }
            }

            if !rollbackClean {
                fputs("Error: rollback encountered errors; inspect warnings above.\n", stderr)
            }
        }

        do {
            // Unload existing job cleanly before replacing binary/plist; validate bootout exit code (P1-R3-08).
            let bootoutCode = runTool("/bin/launchctl", ["bootout", "system/\(HodorConstants.launchDaemonLabel)"])
            guard bootoutCode == 0 || bootoutCode == 3 || bootoutCode == 113 else {
                if hasBinaryBackup { try? fm.removeItem(atPath: backupBinaryPath) }
                fputs("Error: launchctl bootout failed with exit \(bootoutCode); aborting install.\n", stderr)
                exit(1)
            }

            // Avoid copying binary onto itself if invoked from the installed helper path (P1-12).
            let resolvedSelf = URL(fileURLWithPath: selfPath).resolvingSymlinksInPath().path
            let resolvedDest = URL(fileURLWithPath: HodorConstants.binaryInstallPath).resolvingSymlinksInPath().path
            if resolvedSelf != resolvedDest {
                let installCode = runTool("/usr/bin/install", [
                    "-m", "755", "-o", "root", "-g", "wheel",
                    selfPath, HodorConstants.binaryInstallPath
                ])
                guard installCode == 0 else {
                    rollbackPreviousInstall()
                    fputs("Error: failed to install binary to \(HodorConstants.binaryInstallPath); rolled back.\n", stderr)
                    exit(1)
                }
                installedNewBinary = true
            }

            createdSymlink = installConvenienceSymlinkIfSafe()

            let plistData = Data(launchDaemonPlistXML().utf8)
            try plistData.write(to: URL(fileURLWithPath: HodorConstants.plistInstallPath), options: .atomic)
            installedNewPlist = true
            try fm.setAttributes([
                .posixPermissions: 0o644,
                .ownerAccountID: 0,
                .groupOwnerAccountID: 0,
            ], ofItemAtPath: HodorConstants.plistInstallPath)

            let supportDirExisted = fm.fileExists(atPath: store.directoryURL.path)
            try store.ensureDirectory()
            if !supportDirExisted {
                createdSupportDir = true
            }
            if !fm.fileExists(atPath: store.configURL.path) {
                try store.saveConfig(HodorConfig(enabled: false))
                createdInitialConfig = true
            }

            let bootCode = runTool("/bin/launchctl", ["bootstrap", "system", HodorConstants.plistInstallPath])
            guard bootCode == 0 else {
                rollbackPreviousInstall()
                fputs("Error: launchctl bootstrap failed (exit \(bootCode)); rolled back previous installation.\n", stderr)
                exit(1)
            }

            if hasBinaryBackup {
                try? fm.removeItem(atPath: backupBinaryPath)
            }

            print("Installed and started \(HodorConstants.launchDaemonLabel) (XPC: \(HodorConstants.machServiceName)).")
            print("Binary:  \(HodorConstants.binaryInstallPath)")
            print("Symlink: \(HodorConstants.cliSymlinkPath)")
            print("Plist:   \(HodorConstants.plistInstallPath)")
            print("Admin users can now control Hodor without sudo: `hodor on [--for 1h] [--until-unplug]`")
        } catch {
            rollbackPreviousInstall()
            fputs("Error during install: \(error.localizedDescription); rolled back.\n", stderr)
            exit(1)
        }
    }

    /// Transactional, fail-closed uninstall (P0-06, P0-R2-05, P1-09, P1-R3-09, P2-R3-06):
    /// 1. Refuse immediately if recovery state is corrupt, unreadable, or `recoveryRequired`.
    /// 2. If daemon is running, enter maintenance mode and restore via XPC `prepareUninstall()` (abort on failure).
    /// 3. Always attempt label-based `launchctl bootout` and validate exit code (only 0, 3, or 113 allowed).
    /// 4. Acquire exclusive `daemon.lock` for the ENTIRE offline verification & file removal phase.
    /// 5. Independently verify `SleepDisabled` matches expected/handoff target (or `false` when unrecorded).
    /// 6. Remove plist, binary, verified symlink, and support directory LAST, distinguishing ENOENT from errors.
    private static func uninstallDaemon() {
        requireRoot(for: "hodor uninstall")
        let store = StateStore()
        let pmset = PmsetClient()

        let preStateResult = store.loadStateResult()
        let preState: PersistedState?
        switch preStateResult {
        case .missing:
            preState = nil
        case .valid(let s):
            if s.recoveryRequired {
                fputs("Error: Hodor is in recovery-required state (\(s.lastError ?? "unknown")). Run `sudo hodor restore` before uninstalling.\n", stderr)
                exit(1)
            }
            preState = s
        case .corrupt(let msg), .ioError(let msg):
            fputs("Error: recovery state is unreadable (\(msg)). Run `sudo hodor restore` before uninstalling.\n", stderr)
            exit(1)
        }
        let expectedTarget: Bool? = preState?.pendingRestoreTarget
            ?? preState?.originalDisableSleep
            ?? preState?.uninstallVerifiedTarget

        // 1. Live daemon teardown via maintenance mode.
        if store.isDaemonLockHeld() {
            do {
                let (ok, errMsg) = try XPCClient().prepareUninstall()
                guard ok else {
                    fputs("Error: daemon failed to prepare uninstall (\(errMsg ?? "unknown")). Aborting.\n", stderr)
                    exit(1)
                }
            } catch {
                fputs("Error: daemon is running but prepareUninstall XPC failed (\(error)). Aborting.\n", stderr)
                exit(1)
            }
        }

        // 2. Always attempt label-based bootout even if plist was removed externally (P2-R3-06).
        let bootoutCode = runTool("/bin/launchctl", ["bootout", "system/\(HodorConstants.launchDaemonLabel)"])
        guard bootoutCode == 0 || bootoutCode == 3 || bootoutCode == 113 else {
            fputs("Error: launchctl bootout failed with exit code \(bootoutCode). Aborting uninstall.\n", stderr)
            exit(1)
        }

        // 3. Acquire exclusive daemon.lock (waiting up to 3s for daemon exit) and hold through verification & cleanup (P1-09).
        var acquiredFD: Int32?
        for attempt in 0..<30 {
            do {
                if let fd = try store.acquireDaemonLock() {
                    acquiredFD = fd
                    break
                }
            } catch {
                fputs("Error: failed to acquire daemon.lock during uninstall: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
            if attempt < 29 {
                usleep(100_000)
            }
        }
        guard let lockFD = acquiredFD else {
            fputs("Error: daemon still holds daemon.lock after bootout; aborting uninstall to retain recovery state.\n", stderr)
            exit(1)
        }
        defer {
            _ = flock(lockFD, LOCK_UN)
            _ = close(lockFD)
        }

        // 4. Authoritatively verify final SleepDisabled value before deleting recovery evidence (P1-R3-09).
        let postState: PersistedState?
        switch store.loadStateResult() {
        case .missing:
            postState = nil
        case .valid(let s):
            if s.recoveryRequired {
                fputs("Error: recovery-required state detected after stop. Run `sudo hodor restore` first.\n", stderr)
                exit(1)
            }
            postState = s
        case .corrupt(let msg), .ioError(let msg):
            fputs("Error: recovery state unreadable after stop (\(msg)). Run `sudo hodor restore` first.\n", stderr)
            exit(1)
        }

        let needsRestore = (postState?.ownedByHodor == true) || (postState?.pendingRestoreTarget != nil)
        let verifyTarget = postState?.pendingRestoreTarget
            ?? postState?.originalDisableSleep
            ?? postState?.uninstallVerifiedTarget
            ?? expectedTarget

        if needsRestore, let target = verifyTarget {
            do {
                try pmset.setSleepDisabled(target)
                print("Verified SleepDisabled=\(target ? 1 : 0).")
            } catch {
                fputs("Error: failed to restore SleepDisabled=\(target ? 1 : 0): \(error)\n", stderr)
                fputs("Aborting uninstall to preserve recovery state.\n", stderr)
                exit(1)
            }
        } else if let target = verifyTarget {
            // Confirm kernel matches expected/handoff target (preserves user's original `1` cleanly, P1-R3-09).
            guard let actual = pmset.readSleepDisabled(), actual == target else {
                fputs("Error: SleepDisabled verification failed (expected \(target ? 1 : 0)). Aborting uninstall.\n", stderr)
                exit(1)
            }
            print("Verified SleepDisabled=\(target ? 1 : 0).")
        } else {
            // No ownership or handoff record: require SleepDisabled to be explicitly verified `0` (P0-R2-05).
            guard let actual = pmset.readSleepDisabled(), actual == false else {
                fputs("Error: SleepDisabled is not verified 0 (and no original=1 record exists). Run `sudo hodor restore` first. Aborting uninstall.\n", stderr)
                exit(1)
            }
            print("Verified SleepDisabled=0 (normal sleep).")
        }

        // 5. Remove files ONLY after verification succeeded; distinguish ENOENT from inspection/removal errors (P2-R3-06).
        do {
            try removeItemIfPresent(atPath: HodorConstants.plistInstallPath)
            try removeItemIfPresent(atPath: HodorConstants.binaryInstallPath)
            try removeConvenienceSymlinkIfOurs()
            try removeItemIfPresent(atPath: HodorConstants.defaultSupportDirectory)
        } catch {
            fputs("Error: failed to remove Hodor files during uninstall: \(error.localizedDescription)\n", stderr)
            exit(1)
        }

        print("Uninstalled \(HodorConstants.launchDaemonLabel) cleanly.")
    }

    private static func removeItemIfPresent(atPath path: String) throws {
        var st = stat()
        if lstat(path, &st) != 0 {
            if errno == ENOENT { return }
            throw StateStoreError.posixFailure(operation: "lstat(\(path))", code: errno)
        }
        try FileManager.default.removeItem(atPath: path)
    }

    /// Returns `true` if a new symlink was created by this call.
    @discardableResult
    private static func installConvenienceSymlinkIfSafe() -> Bool {
        let fm = FileManager.default
        let localBin = "/usr/local/bin"
        if !fm.fileExists(atPath: localBin) {
            try? fm.createDirectory(atPath: localBin, withIntermediateDirectories: true)
        }
        guard fm.fileExists(atPath: localBin) else { return false }

        var st = stat()
        if lstat(HodorConstants.cliSymlinkPath, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFLNK,
                  let dest = try? fm.destinationOfSymbolicLink(atPath: HodorConstants.cliSymlinkPath),
                  dest == HodorConstants.binaryInstallPath else {
                fputs("Note: skipping \(HodorConstants.cliSymlinkPath) (already exists and is not owned by Hodor).\n", stderr)
                return false
            }
            return false
        }
        do {
            try fm.createSymbolicLink(atPath: HodorConstants.cliSymlinkPath, withDestinationPath: HodorConstants.binaryInstallPath)
            return true
        } catch {
            return false
        }
    }

    private static func removeConvenienceSymlinkIfOurs() throws {
        let fm = FileManager.default
        var st = stat()
        if lstat(HodorConstants.cliSymlinkPath, &st) != 0 {
            if errno == ENOENT { return }
            throw StateStoreError.posixFailure(operation: "lstat(\(HodorConstants.cliSymlinkPath))", code: errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFLNK else {
            return
        }
        let dest = try fm.destinationOfSymbolicLink(atPath: HodorConstants.cliSymlinkPath)
        guard dest == HodorConstants.binaryInstallPath else {
            return
        }
        try fm.removeItem(atPath: HodorConstants.cliSymlinkPath)
    }

    @discardableResult
    private static func runTool(_ path: String, _ args: [String]) -> Int32 {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = args
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            task.waitUntilExit()
            return task.terminationStatus
        } catch {
            return -1
        }
    }

    private static func requireRoot(for action: String) {
        guard SystemInfo.isRoot else {
            fputs("Error: `\(action)` requires root privileges. Try running with sudo.\n", stderr)
            exit(1)
        }
    }

    private static func launchDaemonPlistXML() -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(HodorConstants.launchDaemonLabel)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(HodorConstants.binaryInstallPath)</string>
                <string>daemon</string>
            </array>
            <key>MachServices</key>
            <dict>
                <key>\(HodorConstants.machServiceName)</key>
                <true/>
            </dict>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <true/>
            <key>ThrottleInterval</key>
            <integer>10</integer>
            <key>ProcessType</key>
            <string>Standard</string>
        </dict>
        </plist>
        """
    }

    private static func printUsage() {
        print("""
        Hodor — Hold the door (macOS lid-closed sleep manager)

        Usage:
          hodor status                                    Show live daemon status (no sudo)
          hodor on [--for 30m|1h|2h] [--until-unplug]     Enable via XPC (no sudo for admins)
          hodor off                                       Disable via XPC (no sudo for admins)
          hodor config --low-battery N --recovery-battery M
                                                          Update battery thresholds via XPC (no sudo for admins)
          hodor probe                                     Read hardware telemetry (no sudo)
          sudo hodor restore                              Restore SleepDisabled=original and reset config
          sudo hodor install                              Install LaunchDaemon + XPC service
          sudo hodor uninstall                            Verify SleepDisabled, unload & remove all files
        """)
    }
}
