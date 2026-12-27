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
            let versionPart: String = {
                guard let ver = snap.daemonVersion else { return "" }
                let build = snap.daemonBuild.map { " (\($0))" } ?? ""
                return ", v\(ver)\(build)"
            }()
            print("Daemon:             running (pid \(snap.daemonPID)\(versionPart), XPC connected)")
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

        // Serialize offline/live restore with install/uninstall via root-owned lifecycle.lock (P1-01).
        do {
            try store.withExclusiveLifecycleLock(timeoutSeconds: 10.0) {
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
                }
            }
        } catch {
            fputs("Error: offline restore failed: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    /// Transactional, serialized daemon installation with:
    /// - root-owned `lifecycle.lock` mutual exclusion (P1-01)
    /// - exclusive `daemon.lock` ownership across offline replacement until bootstrap handoff (P1-01)
    /// - phase-aware rollback that never overwrites files if pre-replacement lock acquisition failed (P1-02)
    /// - single-FD atomic binary copy + verified quarantine removal (P0-01, P1-04)
    /// - bounded post-bootstrap readiness check (launchd + XPC PID/version/build/SHA-256) before deleting backups (P1-04)
    private static func installDaemon() {
        requireRoot(for: "hodor install")
        guard let selfPath = BinaryIdentity.currentExecutablePath() else {
            fputs("Error: unable to resolve current executable path.\n", stderr)
            exit(1)
        }

        let store = StateStore()

        do {
            try store.withExclusiveLifecycleLock(timeoutSeconds: 10.0) {
                performSerializedInstall(
                    selfPath: selfPath,
                    store: store
                )
            }
        } catch {
            fputs("Error: cannot start installation: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func performSerializedInstall(
        selfPath: String,
        store: StateStore
    ) {
        let fm = FileManager.default
        var createdSupportDir = false
        let helperDir = URL(fileURLWithPath: HodorConstants.binaryInstallPath).deletingLastPathComponent().path
        let backupBinaryPath = "\(helperDir)/.com.hodor.daemon.bak.\(getpid())"
        var previousPlistData: Data?
        var previousBinarySHA256: String?
        var hasBinaryBackup = false
        var replacedBinary = false
        var replacedPlist = false
        var createdSymlink = false
        var createdInitialConfig = false

        // Capture pre-install daemon PID (if currently reachable) for post-bootstrap readiness verification.
        let previousPID: pid_t? = (try? XPCClient().getStatus())?.daemonPID

        // Pre-flight 1 (P1-09): read existing plist via single O_NOFOLLOW | O_NONBLOCK FD + fstat root/mode check.
        do {
            if let data = try readTrustedRootRegularFileIfPresent(atPath: HodorConstants.plistInstallPath) {
                _ = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
                previousPlistData = data
            }
        } catch {
            fputs("Error: existing plist is unreadable, untrusted, or malformed (\(error.localizedDescription)); aborting install.\n", stderr)
            exit(1)
        }

        // Pre-flight 2: ensure helper directory exists and back up existing binary via single trusted FD (P1-09).
        do {
            if !fm.fileExists(atPath: helperDir) {
                try fm.createDirectory(atPath: helperDir, withIntermediateDirectories: true)
            }
            try fm.setAttributes([.posixPermissions: 0o755, .ownerAccountID: 0, .groupOwnerAccountID: 0], ofItemAtPath: helperDir)
        } catch {
            fputs("Error: cannot prepare \(helperDir): \(error.localizedDescription)\n", stderr)
            exit(1)
        }

        do {
            previousBinarySHA256 = try BinaryIdentity.copyRegularFileAtomically(
                from: HodorConstants.binaryInstallPath,
                to: backupBinaryPath,
                mode: 0o755,
                ownerUID: 0,
                ownerGID: 0,
                requireRootOwnedNonWritable: true
            )
            hasBinaryBackup = true
        } catch StateStoreError.posixFailure(let op, let code) where op == "open(source)" && code == ENOENT {
            // Fresh install: no pre-existing binary to back up.
        } catch {
            fputs("Error: failed to back up existing binary before install (\(error.localizedDescription)); aborting without changes.\n", stderr)
            exit(1)
        }

        var heldDaemonLock: DaemonLockHandle?
        func releaseHeldDaemonLock() {
            heldDaemonLock?.release()
            heldDaemonLock = nil
        }
        defer { releaseHeldDaemonLock() }

        /// Phase 1 recovery (before any file was replaced): keep existing files untouched,
        /// discard unnecessary backup, and reconcile launchd registration separately (P1-02, R3-P1-02).
        func reconcilePreReplacementFailure(reason: String) -> Never {
            releaseHeldDaemonLock()
            if hasBinaryBackup {
                try? fm.removeItem(atPath: backupBinaryPath)
                hasBinaryBackup = false
            }
            var serviceNote = "Existing installation files were left untouched."
            if previousPlistData != nil {
                if isServiceRegisteredInLaunchd() {
                    serviceNote += " Previous LaunchDaemon remains registered."
                } else {
                    let reBoot = runTool("/bin/launchctl", ["bootstrap", "system", HodorConstants.plistInstallPath])
                    if !reBoot.timedOut && reBoot.exitCode == 0 && isServiceRegisteredInLaunchd() {
                        serviceNote += " Previous LaunchDaemon was re-bootstrapped and verified."
                    } else {
                        serviceNote += " Warning: previous LaunchDaemon could not be re-bootstrapped (exit \(reBoot.exitCode)); run `sudo hodor install` again once the previous process exits."
                    }
                }
            }
            fputs("Error: \(reason) \(serviceNote)\n", stderr)
            exit(1)
        }

        /// Phase 2 rollback (after binary/plist replacement began): stop any partially-started new job,
        /// establish exclusive daemon.lock ownership BEFORE any file mutation, restore backups,
        /// re-bootstrap previous plist, and verify restored daemon XPC readiness (P1-02a, P1-02b).
        func rollbackPostReplacement(reason: String) -> Never {
            var rollbackVerified = true

            // Require exclusive daemon.lock ownership before mutating any installed files (P1-02a).
            if heldDaemonLock == nil {
                let rollbackBootout = runTool("/bin/launchctl", ["bootout", "system/\(HodorConstants.launchDaemonLabel)"])
                guard !rollbackBootout.timedOut && (rollbackBootout.exitCode == 0 || rollbackBootout.exitCode == 3 || rollbackBootout.exitCode == 113) else {
                    fputs("Error: \(reason) Rollback aborted before mutating files because launchctl bootout failed (exit \(rollbackBootout.exitCode), timedOut=\(rollbackBootout.timedOut)). Backup retained at \(backupBinaryPath).\n", stderr)
                    exit(1)
                }
                do {
                    heldDaemonLock = try store.acquireDaemonLockLease(timeoutSeconds: 3.0)
                } catch {
                    fputs("Error: \(reason) Rollback aborted before mutating files because exclusive daemon.lock could not be acquired (\(error.localizedDescription)). Backup retained at \(backupBinaryPath).\n", stderr)
                    exit(1)
                }
            }

            if replacedBinary {
                if hasBinaryBackup {
                    do {
                        _ = try BinaryIdentity.copyRegularFileAtomically(
                            from: backupBinaryPath,
                            to: HodorConstants.binaryInstallPath,
                            mode: 0o755,
                            ownerUID: 0,
                            ownerGID: 0,
                            requireRootOwnedNonWritable: true
                        )
                    } catch {
                        rollbackVerified = false
                        fputs("Warning: rollback failed to restore binary (\(error.localizedDescription)); backup retained at \(backupBinaryPath).\n", stderr)
                    }
                } else {
                    do {
                        try removeItemIfPresent(atPath: HodorConstants.binaryInstallPath)
                    } catch {
                        rollbackVerified = false
                        fputs("Warning: rollback failed to remove newly installed binary: \(error.localizedDescription)\n", stderr)
                    }
                }
            }

            if createdSymlink {
                do {
                    try removeConvenienceSymlinkIfOurs()
                } catch {
                    rollbackVerified = false
                    fputs("Warning: rollback failed to remove convenience symlink: \(error.localizedDescription)\n", stderr)
                }
            }

            if replacedPlist {
                if let prev = previousPlistData {
                    do {
                        try prev.write(to: URL(fileURLWithPath: HodorConstants.plistInstallPath), options: .atomic)
                        try fm.setAttributes([
                            .posixPermissions: 0o644,
                            .ownerAccountID: 0,
                            .groupOwnerAccountID: 0,
                        ], ofItemAtPath: HodorConstants.plistInstallPath)
                    } catch {
                        rollbackVerified = false
                        fputs("Warning: rollback failed to restore previous plist: \(error.localizedDescription)\n", stderr)
                    }
                } else {
                    do {
                        try removeItemIfPresent(atPath: HodorConstants.plistInstallPath)
                    } catch {
                        rollbackVerified = false
                        fputs("Warning: rollback failed to remove newly installed plist: \(error.localizedDescription)\n", stderr)
                    }
                }
            }

            if createdInitialConfig {
                do {
                    try removeItemIfPresent(atPath: store.configURL.path)
                } catch {
                    rollbackVerified = false
                    fputs("Warning: rollback failed to remove initial config.json: \(error.localizedDescription)\n", stderr)
                }
            }
            if createdSupportDir {
                // Only remove the support directory if it is empty (`rmdir`) and we atomically created it under daemon.lock.
                if rmdir(store.directoryURL.path) != 0 && errno != ENOENT {
                    rollbackVerified = false
                    fputs("Warning: rollback could not remove newly created support directory (\(String(cString: strerror(errno)))).\n", stderr)
                }
            }

            // Release daemon.lock before re-bootstrapping previous service.
            releaseHeldDaemonLock()

            if previousPlistData != nil {
                let reBoot = runTool("/bin/launchctl", ["bootstrap", "system", HodorConstants.plistInstallPath])
                let restoredReady = !reBoot.timedOut && reBoot.exitCode == 0 && verifyRestoredDaemonReadiness(
                    expectedSHA256: previousBinarySHA256,
                    timeoutSeconds: 5.0
                )
                if !restoredReady {
                    rollbackVerified = false
                    fputs("Warning: rollback restored files but failed to verify previous LaunchDaemon XPC readiness (bootstrap exit \(reBoot.exitCode), timedOut=\(reBoot.timedOut)).\n", stderr)
                }
            }

            // P1-09: Delete backupBinaryPath ONLY after binary, plist, and service readiness are all verified.
            if rollbackVerified && hasBinaryBackup {
                try? fm.removeItem(atPath: backupBinaryPath)
                hasBinaryBackup = false
            }

            if rollbackVerified {
                fputs("Error: \(reason) Rollback completed and previous state verified.\n", stderr)
            } else {
                if hasBinaryBackup {
                    fputs("Warning: backup retained at \(backupBinaryPath).\n", stderr)
                }
                fputs("Error: \(reason) Rollback encountered errors; inspect warnings above.\n", stderr)
            }
            exit(1)
        }

        // Phase 1: Unload existing job and acquire exclusive daemon.lock within 3.0s monotonic deadline.
        let bootout = runTool("/bin/launchctl", ["bootout", "system/\(HodorConstants.launchDaemonLabel)"])
        if bootout.timedOut || !(bootout.exitCode == 0 || bootout.exitCode == 3 || bootout.exitCode == 113) {
            reconcilePreReplacementFailure(
                reason: "launchctl bootout failed (exit \(bootout.exitCode), timedOut=\(bootout.timedOut))."
            )
        }

        do {
            heldDaemonLock = try store.acquireDaemonLockLease(timeoutSeconds: 3.0)
        } catch {
            reconcilePreReplacementFailure(
                reason: "previous daemon did not release daemon.lock within 3s after bootout (\(error.localizedDescription))."
            )
        }

        // Phase 2: Replace binary & plist while holding exclusive daemon.lock.
        do {
            let expectedInstalledSHA256: String
            let resolvedSelf = URL(fileURLWithPath: selfPath).resolvingSymlinksInPath().path
            let resolvedDest = URL(fileURLWithPath: HodorConstants.binaryInstallPath).resolvingSymlinksInPath().path
            if resolvedSelf != resolvedDest {
                expectedInstalledSHA256 = try BinaryIdentity.copyRegularFileAtomically(
                    from: selfPath,
                    to: HodorConstants.binaryInstallPath,
                    mode: 0o755,
                    ownerUID: 0,
                    ownerGID: 0
                )
                replacedBinary = true
            } else {
                guard let existingHash = BinaryIdentity.sha256Hex(atPath: HodorConstants.binaryInstallPath) else {
                    rollbackPostReplacement(reason: "unable to compute SHA-256 of installed binary.")
                }
                expectedInstalledSHA256 = existingHash
            }

            // Clear quarantine xattr explicitly: accept 0 or ENOATTR, fail on any other error (P1-04).
            if removexattr(HodorConstants.binaryInstallPath, "com.apple.quarantine", XATTR_NOFOLLOW) != 0 {
                let err = errno
                if err != ENOATTR {
                    rollbackPostReplacement(
                        reason: "failed to clear com.apple.quarantine on installed binary (\(String(cString: strerror(err))), errno=\(err))."
                    )
                }
            }

            let symlinkResult = installConvenienceSymlinkIfSafe()
            if case .created = symlinkResult {
                createdSymlink = true
            }

            let plistData = Data(launchDaemonPlistXML().utf8)
            try plistData.write(to: URL(fileURLWithPath: HodorConstants.plistInstallPath), options: .atomic)
            replacedPlist = true
            try fm.setAttributes([
                .posixPermissions: 0o644,
                .ownerAccountID: 0,
                .groupOwnerAccountID: 0,
            ], ofItemAtPath: HodorConstants.plistInstallPath)

            createdSupportDir = try store.ensureDirectoryTrackingCreation()
            if !fm.fileExists(atPath: store.configURL.path) {
                try store.saveConfig(HodorConfig(enabled: false))
                createdInitialConfig = true
            }

            // Controlled handoff: release daemon.lock ONLY immediately before launchctl bootstrap.
            releaseHeldDaemonLock()

            let boot = runTool("/bin/launchctl", ["bootstrap", "system", HodorConstants.plistInstallPath])
            if !boot.timedOut && boot.exitCode != 0 {
                rollbackPostReplacement(reason: "launchctl bootstrap failed (exit \(boot.exitCode)).")
            }

            // Keep backups until bounded readiness check confirms launchd registration + fresh PID + version/build/SHA-256 (P1-04).
            guard let verifiedSnap = verifyInstalledDaemonReadiness(
                expectedSHA256: expectedInstalledSHA256,
                previousPID: previousPID,
                timeoutSeconds: 5.0
            ) else {
                let timeoutDetail = boot.timedOut ? " (launchctl bootstrap timed out)" : ""
                rollbackPostReplacement(
                    reason: "installed daemon failed post-bootstrap readiness verification within 5s\(timeoutDetail)."
                )
            }

            // Readiness confirmed — safe to discard backup now.
            if hasBinaryBackup {
                try? fm.removeItem(atPath: backupBinaryPath)
                hasBinaryBackup = false
            }

            print("Installed and verified \(HodorConstants.launchDaemonLabel) (pid \(verifiedSnap.daemonPID), v\(HodorVersion.marketingVersion) (\(HodorVersion.buildNumber)), XPC: \(HodorConstants.machServiceName)).")
            print("Binary:  \(HodorConstants.binaryInstallPath)")
            switch symlinkResult {
            case .created, .alreadyConfigured:
                print("Symlink: \(HodorConstants.cliSymlinkPath)")
            case .skipped(let reason):
                print("Symlink: skipped (\(reason))")
            }
            print("Plist:   \(HodorConstants.plistInstallPath)")
            if case .skipped = symlinkResult {
                print("Admin users can now control Hodor without sudo: `\(HodorConstants.binaryInstallPath) on [--for 1h] [--until-unplug]`")
            } else {
                print("Admin users can now control Hodor without sudo: `hodor on [--for 1h] [--until-unplug]`")
            }
        } catch {
            rollbackPostReplacement(reason: "error during install: \(error.localizedDescription).")
        }
    }

    private static func isServiceRegisteredInLaunchd(timeoutSeconds: TimeInterval = 5.0) -> Bool {
        guard timeoutSeconds > 0 else { return false }
        let res = runTool("/bin/launchctl", ["print", "system/\(HodorConstants.launchDaemonLabel)"], timeoutSeconds: timeoutSeconds)
        return !res.timedOut && res.exitCode == 0
    }

    /// Strictly bounded readiness verification for a newly installed daemon: clamps nested launchctl and XPC
    /// timeouts to the exact remaining outer monotonic budget so total wait never exceeds `timeoutSeconds`.
    private static func verifyInstalledDaemonReadiness(
        expectedSHA256: String,
        previousPID: pid_t?,
        timeoutSeconds: TimeInterval
    ) -> HodorStatusSnapshot? {
        guard timeoutSeconds > 0 else { return nil }
        let deadlineNanos = DispatchTime.now().uptimeNanoseconds &+ UInt64(timeoutSeconds * 1_000_000_000)
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadlineNanos { break }
            let remainingLaunchctl = Double(deadlineNanos - now) / 1_000_000_000.0
            if remainingLaunchctl <= 0.005 { break }
            if isServiceRegisteredInLaunchd(timeoutSeconds: min(2.0, remainingLaunchctl)) {
                let afterLaunchctl = DispatchTime.now().uptimeNanoseconds
                if afterLaunchctl >= deadlineNanos { break }
                let remainingXPC = Double(deadlineNanos - afterLaunchctl) / 1_000_000_000.0
                if remainingXPC <= 0.005 { break }
                if let snap = try? XPCClient(timeoutSeconds: min(2.0, remainingXPC)).getStatus() {
                    let pidFresh = snap.daemonPID > 0 && (previousPID == nil || snap.daemonPID != previousPID)
                    let versionOK = snap.daemonVersion == HodorVersion.marketingVersion
                        && snap.daemonBuild == HodorVersion.buildNumber
                    let hashOK = snap.daemonBinarySHA256 == expectedSHA256
                    if pidFresh && versionOK && hashOK {
                        return snap
                    }
                }
            }
            let afterProbe = DispatchTime.now().uptimeNanoseconds
            if afterProbe >= deadlineNanos { break }
            let sleepMicros = min(UInt64(150_000), (deadlineNanos - afterProbe) / 1_000)
            if sleepMicros > 0 {
                usleep(useconds_t(sleepMicros))
            }
        }
        return nil
    }

    /// Strictly bounded readiness verification for a rolled-back previous daemon (P1-02b).
    private static func verifyRestoredDaemonReadiness(
        expectedSHA256: String?,
        timeoutSeconds: TimeInterval
    ) -> Bool {
        guard timeoutSeconds > 0 else { return false }
        let deadlineNanos = DispatchTime.now().uptimeNanoseconds &+ UInt64(timeoutSeconds * 1_000_000_000)
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadlineNanos { break }
            let remainingLaunchctl = Double(deadlineNanos - now) / 1_000_000_000.0
            if remainingLaunchctl <= 0.005 { break }
            if isServiceRegisteredInLaunchd(timeoutSeconds: min(2.0, remainingLaunchctl)) {
                let afterLaunchctl = DispatchTime.now().uptimeNanoseconds
                if afterLaunchctl >= deadlineNanos { break }
                let remainingXPC = Double(deadlineNanos - afterLaunchctl) / 1_000_000_000.0
                if remainingXPC <= 0.005 { break }
                if let snap = try? XPCClient(timeoutSeconds: min(2.0, remainingXPC)).getStatus(),
                   snap.daemonPID > 0 {
                    if let expectedSHA256, let reportedSHA = snap.daemonBinarySHA256 {
                        if reportedSHA == expectedSHA256 { return true }
                    } else {
                        // Legacy pre-1.0 daemon without SHA-256 metadata responded over XPC.
                        return true
                    }
                }
            }
            let afterProbe = DispatchTime.now().uptimeNanoseconds
            if afterProbe >= deadlineNanos { break }
            let sleepMicros = min(UInt64(150_000), (deadlineNanos - afterProbe) / 1_000)
            if sleepMicros > 0 {
                usleep(useconds_t(sleepMicros))
            }
        }
        return false
    }

    /// Transactional, serialized, fail-closed uninstall (P0-06, P0-R2-05, P1-01, P1-09, P1-R3-09, P2-R3-06).
    private static func uninstallDaemon() {
        requireRoot(for: "hodor uninstall")
        let store = StateStore()

        do {
            try store.withExclusiveLifecycleLock(timeoutSeconds: 10.0) {
                performSerializedUninstall(store: store)
            }
        } catch {
            fputs("Error: cannot start uninstall: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func performSerializedUninstall(store: StateStore) {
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

        // 1. Live daemon teardown via maintenance mode (if daemon currently holds daemon.lock or legacy lock).
        // P1-09: If initialDaemonLock succeeds (daemon offline), hold it continuously across bootout & cleanup
        // to eliminate TOCTOU; if prepareUninstall succeeded and bootout/lock fails, recover daemon out of maintenanceMode.
        var heldLockLease: DaemonLockHandle?
        var preparedMaintenanceMode = false
        do {
            heldLockLease = try store.acquireDaemonLockLease()
        } catch {
            fputs("Error: cannot inspect daemon.lock before uninstall: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
        defer {
            heldLockLease?.release()
        }

        if heldLockLease == nil {
            // Daemon IS running; request maintenance-mode restore via XPC.
            do {
                let (ok, errMsg) = try XPCClient().prepareUninstall()
                guard ok else {
                    fputs("Error: daemon failed to prepare uninstall (\(errMsg ?? "unknown")). Aborting.\n", stderr)
                    exit(1)
                }
                preparedMaintenanceMode = true
            } catch {
                fputs("Error: daemon is running but prepareUninstall XPC failed (\(error)). Aborting.\n", stderr)
                exit(1)
            }
        }

        func recoverDaemonFromMaintenanceIfNeeded() {
            guard preparedMaintenanceMode else { return }
            // Sending setEnabled(false) exits maintenanceMode cleanly if daemon is still reachable over XPC.
            if (try? XPCClient(timeoutSeconds: 2.0).setEnabled(false)) != nil {
                return
            }
            if !isServiceRegisteredInLaunchd(timeoutSeconds: 2.0) {
                var plistStat = stat()
                var binStat = stat()
                if lstat(HodorConstants.plistInstallPath, &plistStat) == 0,
                   (plistStat.st_mode & S_IFMT) == S_IFREG,
                   plistStat.st_uid == 0,
                   (plistStat.st_mode & 0o022) == 0,
                   lstat(HodorConstants.binaryInstallPath, &binStat) == 0,
                   (binStat.st_mode & S_IFMT) == S_IFREG,
                   binStat.st_uid == 0,
                   (binStat.st_mode & 0o022) == 0 {
                    _ = runTool("/bin/launchctl", ["bootstrap", "system", HodorConstants.plistInstallPath], timeoutSeconds: 5.0)
                }
            }
        }

        // 2. Always attempt label-based bootout even if plist was removed externally.
        let bootout = runTool("/bin/launchctl", ["bootout", "system/\(HodorConstants.launchDaemonLabel)"])
        guard !bootout.timedOut && (bootout.exitCode == 0 || bootout.exitCode == 3 || bootout.exitCode == 113) else {
            recoverDaemonFromMaintenanceIfNeeded()
            fputs("Error: launchctl bootout failed (exit \(bootout.exitCode), timedOut=\(bootout.timedOut)). Aborting uninstall.\n", stderr)
            exit(1)
        }

        // 3. Acquire exclusive daemon.lock (and legacy lock if present) if we did not already hold it.
        if heldLockLease == nil {
            do {
                heldLockLease = try store.acquireDaemonLockLease(timeoutSeconds: 3.0)
            } catch {
                recoverDaemonFromMaintenanceIfNeeded()
                fputs("Error: daemon still holds daemon.lock after bootout (\(error.localizedDescription)); aborting uninstall to retain recovery state.\n", stderr)
                exit(1)
            }
        }

        // 4. Authoritatively verify final SleepDisabled value before deleting recovery evidence.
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
            guard let actual = pmset.readSleepDisabled(), actual == target else {
                fputs("Error: SleepDisabled verification failed (expected \(target ? 1 : 0)). Aborting uninstall.\n", stderr)
                exit(1)
            }
            print("Verified SleepDisabled=\(target ? 1 : 0).")
        } else {
            guard let actual = pmset.readSleepDisabled(), actual == false else {
                fputs("Error: SleepDisabled is not verified 0 (and no original=1 record exists). Run `sudo hodor restore` first. Aborting uninstall.\n", stderr)
                exit(1)
            }
            print("Verified SleepDisabled=0 (normal sleep).")
        }

        // 5. Remove files ONLY after verification succeeded; distinguish ENOENT from inspection/removal errors.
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

    /// Reads a root-owned, non-group/world-writable regular file via a single `O_NOFOLLOW | O_NONBLOCK` FD (P1-09).
    /// Returns `nil` only when the path does not exist (`ENOENT`).
    private static func readTrustedRootRegularFileIfPresent(atPath path: String) throws -> Data? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            if errno == ELOOP {
                throw StateStoreError.insecurePath("\(path) is a symlink")
            }
            throw StateStoreError.posixFailure(operation: "open(\(path))", code: errno)
        }
        defer { _ = close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw StateStoreError.posixFailure(operation: "fstat(\(path))", code: errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw StateStoreError.insecurePath("\(path) is not a regular file")
        }
        guard st.st_uid == 0 else {
            throw StateStoreError.insecurePath("\(path) is not owned by root (uid=\(st.st_uid))")
        }
        guard (st.st_mode & 0o022) == 0 else {
            throw StateStoreError.insecurePath("\(path) has insecure group/world write permissions")
        }

        var data = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = read(fd, &buf, buf.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw StateStoreError.posixFailure(operation: "read(\(path))", code: errno)
            }
            if n == 0 { break }
            data.append(buf, count: n)
        }
        return data
    }

    private enum ConvenienceSymlinkResult {
        case created
        case alreadyConfigured
        case skipped(reason: String)
    }

    /// Installs the `/usr/local/bin/hodor` convenience symlink only when `/usr/local` and `/usr/local/bin`
    /// are trusted root-owned, non-group/world-writable directories (P0-06).
    private static func installConvenienceSymlinkIfSafe() -> ConvenienceSymlinkResult {
        let fm = FileManager.default
        for dir in ["/usr/local", "/usr/local/bin"] {
            if mkdir(dir, 0o755) == 0 {
                let fd = open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else {
                    return .skipped(reason: "unable to verify newly created \(dir)")
                }
                defer { _ = close(fd) }
                var createdStat = stat()
                guard fstat(fd, &createdStat) == 0,
                      (createdStat.st_mode & S_IFMT) == S_IFDIR,
                      createdStat.st_uid == 0,
                      fchown(fd, 0, 0) == 0,
                      fchmod(fd, 0o755) == 0 else {
                    return .skipped(reason: "unable to secure \(dir)")
                }
            } else if errno == EEXIST {
                var dirStat = stat()
                guard lstat(dir, &dirStat) == 0,
                      (dirStat.st_mode & S_IFMT) == S_IFDIR,
                      dirStat.st_uid == 0,
                      (dirStat.st_mode & 0o022) == 0 else {
                    return .skipped(reason: "\(dir) is not root-owned or is group/world-writable")
                }
            } else {
                return .skipped(reason: "cannot prepare \(dir)")
            }
        }
        let localBin = "/usr/local/bin"
        guard fm.fileExists(atPath: localBin) else {
            return .skipped(reason: "\(localBin) does not exist")
        }

        var st = stat()
        if lstat(HodorConstants.cliSymlinkPath, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFLNK,
                  let dest = try? fm.destinationOfSymbolicLink(atPath: HodorConstants.cliSymlinkPath),
                  dest == HodorConstants.binaryInstallPath else {
                fputs("Note: skipping \(HodorConstants.cliSymlinkPath) (already exists and is not owned by Hodor).\n", stderr)
                return .skipped(reason: "already exists and is not owned by Hodor")
            }
            return .alreadyConfigured
        }
        do {
            try fm.createSymbolicLink(atPath: HodorConstants.cliSymlinkPath, withDestinationPath: HodorConstants.binaryInstallPath)
            return .created
        } catch {
            return .skipped(reason: "symlink creation failed: \(error.localizedDescription)")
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

    private struct ToolRunResult {
        let exitCode: Int32
        let timedOut: Bool
    }

    @discardableResult
    private static func runTool(_ path: String, _ args: [String], timeoutSeconds: TimeInterval = 15.0) -> ToolRunResult {
        let outcome = PrivilegedHelperRunner.runProcessInOwnGroup(
            executablePath: path,
            argvStrings: [path] + args,
            timeoutSeconds: timeoutSeconds,
            classifyAppleScriptErrors: false
        )
        switch outcome {
        case .succeeded:
            return ToolRunResult(exitCode: 0, timedOut: false)
        case .timedOut:
            return ToolRunResult(exitCode: -1, timedOut: true)
        case .failed(let code, _):
            return ToolRunResult(exitCode: code, timedOut: false)
        case .cancelled, .authorizationDenied:
            return ToolRunResult(exitCode: -1, timedOut: false)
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
