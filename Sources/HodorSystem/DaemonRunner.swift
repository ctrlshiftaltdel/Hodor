import CoreFoundation
import Darwin
import Foundation
import HodorCore

/// Main lifecycle coordinator for the privileged Hodor LaunchDaemon.
///
/// Concurrency & Responsiveness Architecture (P0-R2-01, P1-04):
/// - The main thread runs `CFRunLoopRunInMode(.defaultMode, 1e10, false)` with backoff on `.finished`/`.stopped`,
///   pumping both `CFRunLoopGetMain()` (required for `IOPSNotificationCreateRunLoopSource`) AND `DispatchQueue.main`
///   (used by IOKit ports and signals) without ever blocking on `pmset` subprocesses or spinning at 100% CPU (P0-05).
/// - `workQueue` (dedicated serial queue) owns all mutable state (`state`, `lastKnownValidConfig`,
///   timers, `maintenanceMode`, `xpcServer`) and executes `ReconcileExecutor` + `PmsetClient` synchronously in order.
public final class DaemonRunner: XPCCommandHandling, @unchecked Sendable {
    private static let maintenanceLeaseSeconds: TimeInterval = 300.0
    private static let maxDeadlineTimerInterval: TimeInterval = 365.0 * 24.0 * 60.0 * 60.0

    private let store: DaemonStateStoring
    private let pmset: PmsetControlling
    private let simulatedPower: PowerSnapshot?
    private let bootIDProvider: @Sendable () -> String?
    private let displayProbe: @Sendable () -> DisplayPresence
    private let lidProvider: @Sendable () -> LidState
    private let powerProvider: @Sendable () -> PowerSnapshot
    private let thermalProvider: @Sendable () -> ThermalLevel
    private let nowProvider: @Sendable () -> Date
    private let daemonBinarySHA256: String?
    private let workQueue = DispatchQueue(label: "com.hodor.daemon.work")

    // Mutable fields strictly confined to `workQueue`:
    private var state: PersistedState
    private var lastKnownValidConfig: HodorConfig?
    private var pendingRollbackConfig: HodorConfig?
    private var rollbackCrashGuardOnDisk: Bool = false
    private var hadDurablePendingRestore: Bool = false
    private var currentLid: LidState = .unknown
    private var currentPower: PowerSnapshot = PowerSnapshot(onAC: false, percent: nil, isValid: false)
    private var currentThermal: ThermalLevel = .nominal
    private var maintenanceMode: Bool = false
    private var maintenanceLeaseTimer: DispatchSourceTimer?
    private var deadlineTimer: DispatchSourceTimer?
    private var retryTimer: DispatchSourceTimer?
    private var retryBackoffSeconds: TimeInterval = 2.0
    private var isShuttingDownOnWorkQueue: Bool = false
    private var xpcServer: XPCServer?

    // Main-runloop / lifecycle handles (main thread only):
    private var isShuttingDown: Bool = false
    private var daemonLockLease: DaemonLockHandle?
    private var clamshellMonitor: ClamshellMonitor?
    private var powerMonitor: PowerSourceMonitor?
    private var thermalObserver: NSObjectProtocol?
    private var clockObserver: NSObjectProtocol?
    private var signalSources: [DispatchSourceSignal] = []

    public init(
        store: DaemonStateStoring = StateStore(),
        pmset: PmsetControlling = PmsetClient(),
        simulatedPower: PowerSnapshot? = nil,
        bootIDProvider: @escaping @Sendable () -> String? = { SystemInfo.currentBootSessionID() },
        displayProbe: @escaping @Sendable () -> DisplayPresence = { DisplayProbe.detect() },
        lidProvider: @escaping @Sendable () -> LidState = { ClamshellMonitor.readCurrentLidState() },
        powerProvider: @escaping @Sendable () -> PowerSnapshot = { PowerSourceMonitor.readCurrentSnapshot() },
        thermalProvider: @escaping @Sendable () -> ThermalLevel = { SystemInfo.currentThermalLevel() },
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        daemonBinarySHA256: String? = BinaryIdentity.currentExecutablePath().flatMap { BinaryIdentity.sha256Hex(atPath: $0) }
    ) {
        self.store = store
        self.pmset = pmset
        self.simulatedPower = simulatedPower
        self.bootIDProvider = bootIDProvider
        self.displayProbe = displayProbe
        self.lidProvider = lidProvider
        self.powerProvider = powerProvider
        self.thermalProvider = thermalProvider
        self.nowProvider = nowProvider
        self.daemonBinarySHA256 = daemonBinarySHA256
        self.state = PersistedState()
    }

    public func run() -> Never {
        do {
            try store.ensureDirectory()
            guard let lease = try store.acquireDaemonLockLease() else {
                HodorLog.daemon.error("Another Hodor daemon instance already holds daemon.lock; exiting")
                exit(1)
            }
            daemonLockLease = lease
        } catch {
            HodorLog.daemon.error("Failed to initialize support directory/lock: \(error.localizedDescription, privacy: .public)")
            exit(1)
        }

        // Load recovery state IMMEDIATELY after acquiring lock and BEFORE PID publication or monitors (P0-R3-05).
        loadInitialStateOnWorkQueue()

        // PID publication is nonfatal so an unrelated PID-file failure can never block recovery (P0-R3-05).
        do {
            try store.savePID(getpid())
        } catch {
            HodorLog.store.warning("Nonfatal: failed to publish daemon.pid: \(error.localizedDescription, privacy: .public)")
        }

        setupSignalHandlers()

        let clamshell = ClamshellMonitor { [weak self] event in
            guard let self else { return }
            self.workQueue.async {
                switch event {
                case .lidChanged(let lid):
                    self.currentLid = lid
                    self.reconcileOnWorkQueue(lidChanged: true)
                case .baselineUpdated(let lid):
                    self.currentLid = lid
                    self.reconcileOnWorkQueue(lidChanged: false)
                case .systemWoke(let lid):
                    self.currentLid = lid
                    self.currentPower = self.simulatedPower ?? self.powerProvider()
                    self.currentThermal = self.thermalProvider()
                    HodorLog.power.notice("System woke; re-reconciling state (lid=\(self.currentLid.rawValue, privacy: .public))")
                    self.reconcileOnWorkQueue(lidChanged: false)
                }
            }
        }
        guard clamshell.start() else {
            HodorLog.daemon.error("ClamshellMonitor failed to start; restoring any managed hold before exit")
            recoverManagedHoldBeforeStartupExit()
            exit(1)
        }
        self.clamshellMonitor = clamshell

        // Sample power inside `workQueue` and deduplicate unchanged snapshots (P0-03, P2-01).
        let powerMon = PowerSourceMonitor { [weak self] _ in
            guard let self else { return }
            self.workQueue.async {
                let nextPower = self.simulatedPower ?? self.powerProvider()
                guard nextPower != self.currentPower else { return }
                self.currentPower = nextPower
                self.reconcileOnWorkQueue(lidChanged: false)
            }
        }
        guard powerMon.start() else {
            HodorLog.daemon.error("PowerSourceMonitor failed to start; restoring any managed hold before exit")
            clamshell.stop()
            recoverManagedHoldBeforeStartupExit()
            exit(1)
        }
        self.powerMonitor = powerMon

        // Apple requirement (P0-07): read `ProcessInfo.processInfo.thermalState` BEFORE registering observer.
        let processInfo = ProcessInfo.processInfo
        _ = thermalProvider()

        // P0-03: Synchronously capture initial telemetry and run initial reconciliation BEFORE
        // activating NotificationCenter observers or resuming the XPC listener.
        workQueue.sync {
            self.currentLid = self.lidProvider()
            self.currentPower = self.simulatedPower ?? self.powerProvider()
            self.currentThermal = self.thermalProvider()

            HodorLog.daemon.notice(
                "Hodor daemon started (pid=\(getpid()), lid=\(self.currentLid.rawValue, privacy: .public), thermal=\(self.currentThermal.rawValue, privacy: .public), bootID=\(self.bootIDProvider() ?? "nil", privacy: .public))"
            )
            self.reconcileOnWorkQueue(lidChanged: false)
        }

        // Sample thermal inside `workQueue` to prevent out-of-order stale snapshots (P0-03).
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: processInfo,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.workQueue.async {
                let nextThermal = self.thermalProvider()
                guard nextThermal != self.currentThermal else { return }
                self.currentThermal = nextThermal
                HodorLog.power.notice("Thermal state changed: \(nextThermal.rawValue, privacy: .public)")
                self.reconcileOnWorkQueue(lidChanged: false)
            }
        }

        // Reconcile wall-clock deadlines on system clock adjustments (P2-R3-03).
        clockObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSSystemClockDidChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.workQueue.async {
                HodorLog.daemon.notice("System clock changed; reconciling deadlines")
                self.reconcileOnWorkQueue(lidChanged: false)
            }
        }

        // Re-check power/thermal after registering observers to close any startup transition window.
        workQueue.sync {
            let refreshedPower = self.simulatedPower ?? self.powerProvider()
            let refreshedThermal = self.thermalProvider()
            if refreshedPower != self.currentPower || refreshedThermal != self.currentThermal {
                self.currentPower = refreshedPower
                self.currentThermal = refreshedThermal
                self.reconcileOnWorkQueue(lidChanged: false)
            }
        }

        // Safely publish `xpcServer` under `workQueue` before resuming incoming connections (P0-03).
        let xpc = XPCServer(handler: self)
        workQueue.sync {
            self.xpcServer = xpc
        }
        xpc.start()

        // Pump CFRunLoopGetMain() with explicit mode result checking to prevent 100% CPU spin
        // if all runloop sources are removed during teardown (P0-R2-01, P0-05).
        while !isShuttingDown {
            let result = CFRunLoopRunInMode(.defaultMode, 1e10, false)
            if result == .finished || result == .stopped {
                usleep(100_000)
            }
        }
        exit(0)
    }

    public func loadInitialStateOnWorkQueue() {
        workQueue.sync {
            switch store.loadStateResult() {
            case .valid(var loaded):
                loaded.durableOwnershipEstablished = loaded.ownedByHodor
                loaded.ownershipSyncPending = loaded.ownedByHodor
                self.hadDurablePendingRestore = (loaded.pendingRestoreTarget != nil)
                self.state = loaded
            case .missing:
                self.hadDurablePendingRestore = false
                self.state = PersistedState()
            case .corrupt(let msg), .ioError(let msg):
                HodorLog.store.error("Recovery state load failed: \(msg, privacy: .public)")
                self.hadDurablePendingRestore = false
                self.state = PersistedState(
                    recoveryRequired: true,
                    lastError: "Recovery state unreadable (\(msg)). Run `sudo hodor restore` to reset safely."
                )
            }
            if case .valid(let cfg) = store.loadConfigResult() {
                self.lastKnownValidConfig = cfg
            }
        }
    }

    /// Transactional degraded startup recovery (P0-R3-05, P1-R4-04):
    /// Reuses `Reconciler` + `ReconcileExecutor` so failed config resets preserve `pendingConfigReset`
    /// and successful manual recovery cleanly clears `recoveryRequired` & `manualRecoveryInProgress`.
    public func recoverManagedHoldBeforeStartupExit() {
        workQueue.sync {
            guard self.state.ownedByHodor
                || self.state.pendingRestoreTarget != nil
                || self.state.pendingConfigReset else {
                return
            }
            let now = self.nowProvider()
            let config: HodorConfig
            let configUnavailable: Bool
            switch self.store.loadConfigResult() {
            case .valid(let loaded):
                config = loaded
                configUnavailable = false
            case .missing:
                let fallback = self.disabledConfigPreservingCachedThresholds(now: now)
                config = fallback.config
                configUnavailable = fallback.configUnavailable
            case .corrupt, .ioError:
                if let cached = self.lastKnownValidConfig {
                    config = cached
                    configUnavailable = false
                } else {
                    config = HodorConfig(enabled: true)
                    configUnavailable = true
                }
            }

            if self.state.ownedByHodor && self.state.pendingRestoreTarget == nil {
                self.state.pendingRestoreTarget = self.state.originalDisableSleep ?? false
            }
            if self.state.ownedByHodor || config.enabled {
                self.state.pendingConfigReset = true
            }
            self.state.pendingEmergencySleep = false
            self.state.pendingIntentUncommitted = true

            // Sample live telemetry before degraded reconciliation so same-boot safety latches
            // (especially `thermalLatched` when `currentThermal` defaults to `.nominal`) are
            // evaluated against actual hardware state rather than uninitialized defaults (P0-R5-01).
            self.currentLid = self.lidProvider()
            self.currentPower = self.simulatedPower ?? self.powerProvider()
            self.currentThermal = self.thermalProvider()

            // Preserve the real current boot ID so Reconciler can detect an older boot session
            // and authorize the P0-04 reboot safety release even under sustained storage failure.
            let inputs = ReconcileInputs(
                config: config,
                lid: self.currentLid,
                lidChanged: false,
                power: self.currentPower,
                display: .unknown,
                thermal: self.currentThermal,
                sleepDisabledActual: nil,
                currentBootID: self.bootIDProvider(),
                maintenanceMode: false,
                configUnavailable: configUnavailable
            )
            let result = Reconciler.reconcile(state: self.state, inputs: inputs, now: now)
            let outcome = ReconcileExecutor.execute(
                currentState: self.state,
                result: result,
                store: self.store,
                power: self.pmset,
                now: now,
                fallbackResetConfig: self.lastKnownValidConfig
            )
            self.state = outcome.finalState
            if outcome.succeeded {
                // P2-R5-03: Clear misleading boot-session refusal error after clean degraded startup recovery.
                if self.state.lastError == "Unable to determine system boot session identity; refusing to hold" {
                    self.state.lastError = nil
                    try? self.store.saveState(self.state)
                }
                HodorLog.daemon.notice("Startup degraded recovery completed cleanly")
            } else {
                HodorLog.daemon.error("Startup degraded recovery incomplete (pending recovery preserved): \(outcome.errorMessage ?? "unknown", privacy: .public)")
            }
        }
    }

    // MARK: - XPCCommandHandling

    public func handleSetEnabled(
        _ enabled: Bool,
        durationSeconds: Double,
        untilUnplug: Bool,
        completion: @escaping @Sendable (Bool, String?) -> Void
    ) {
        workQueue.async { [weak self] in
            guard let self else {
                completion(false, "Daemon deallocated")
                return
            }
            if self.isShuttingDownOnWorkQueue {
                completion(false, "Daemon is shutting down")
                return
            }
            if !enabled && self.maintenanceMode {
                self.exitMaintenanceModeOnWorkQueue()
            } else if self.maintenanceMode {
                completion(false, "Daemon is in uninstall maintenance mode")
                return
            }
            if self.state.recoveryRequired {
                completion(false, self.state.lastError ?? "Recovery required; run `sudo hodor restore`")
                return
            }
            if enabled && (self.state.pendingRestoreTarget != nil || self.state.pendingConfigReset || self.pendingRollbackConfig != nil) {
                completion(false, "Cannot enable while a sleep restoration or reset is still pending")
                return
            }

            let bootID = self.bootIDProvider()
            if enabled && bootID == nil {
                completion(false, "Unable to read current boot session ID")
                return
            }

            // Pre-validate preset & safety eligibility BEFORE mutating config.json (P1-R3-04).
            if enabled {
                if self.state.lowBatteryLatched {
                    completion(false, "Refused: low-battery protection is active")
                    return
                }
                if self.state.thermalLatched {
                    completion(false, "Refused: thermal protection is active")
                    return
                }
                if !self.currentPower.isValid || (!self.currentPower.onAC && self.currentPower.percent == nil) {
                    completion(false, "Refused: power telemetry unavailable")
                    return
                }
                if untilUnplug && !self.currentPower.onAC {
                    completion(false, "Refused: --until-unplug requires AC power")
                    return
                }
            }

            let previousConfig: HodorConfig
            switch self.store.loadConfigResult() {
            case .valid(let loaded):
                previousConfig = loaded
                self.lastKnownValidConfig = loaded
            case .missing:
                // P1-R10-02 & P1-R11-01: Invalidate any cached enabled session and any pending enabled
                // rollback immediately on confirmed absence while preserving cached custom safety thresholds.
                if !enabled {
                    self.pendingRollbackConfig = nil
                }
                previousConfig = self.disabledConfigPreservingCachedThresholds(now: self.nowProvider()).config
            case .corrupt(let msg), .ioError(let msg):
                if enabled {
                    completion(false, "Cannot read existing config safely: \(msg)")
                    return
                }
                // P2-R5-03: Allow fail-safe disable even when config.json is unreadable or corrupt.
                previousConfig = self.lastKnownValidConfig ?? HodorConfig()
            }

            let now = self.nowProvider()
            var cfg = previousConfig
            cfg.enabled = enabled
            cfg.deadline = (enabled && durationSeconds > 0) ? now.addingTimeInterval(durationSeconds) : nil
            cfg.untilUnplug = enabled ? untilUnplug : false
            cfg.sessionBootID = enabled ? bootID : nil
            cfg.updatedAt = now

            do {
                try self.store.saveConfig(cfg)
                self.lastKnownValidConfig = cfg
                self.pendingRollbackConfig = nil
            } catch {
                let isPostCommit = (error as? PostCommitError)?.isPostCommitFailure ?? false
                if isPostCommit {
                    if enabled {
                        // P0-R4-02 & P1-01: Route post-commit enable failure through verified compensation so a rejected
                        // enable can NEVER activate or leave SleepDisabled=1 on disk (or lose previous session config).
                        self.compensateFailedEnableOnWorkQueue(previousConfig: previousConfig)
                    } else {
                        // P1-R6-02: Primary config.json already holds enabled=false; sync cache before reconciling.
                        self.lastKnownValidConfig = cfg
                        self.pendingRollbackConfig = nil
                        _ = self.reconcileOnWorkQueue(lidChanged: false)
                    }
                }
                completion(false, "Failed to save config: \(error.localizedDescription)")
                return
            }

            let outcome = self.reconcileOnWorkQueue(lidChanged: false)

            // P2-R3-07 & P1-R4-09: Reuse the verified SleepDisabled readback from ReconcileExecutor
            // instead of issuing a redundant synchronous pmset subprocess call.
            let verifiedActive = enabled
                && outcome.succeeded
                && self.state.ownedByHodor
                && outcome.verifiedSleepDisabled == true

            if enabled && !verifiedActive {
                let reason: String
                if !outcome.succeeded {
                    reason = outcome.errorMessage ?? self.state.lastError ?? "Reconciliation failed"
                } else if self.state.lowBatteryLatched {
                    reason = "Refused: low-battery protection is active"
                } else if self.state.thermalLatched {
                    reason = "Refused: thermal protection is active"
                } else if untilUnplug && !self.currentPower.onAC {
                    reason = "Refused: --until-unplug requires AC power"
                } else if let err = self.state.lastError {
                    reason = err
                } else {
                    reason = "Refused: unable to verify SleepDisabled=1 activation"
                }

                // P0-R4-01, P1-01 & P1-R13-01: Run complete compensating transaction. If reconciliation
                // already observed `.missing` or committed a config reset, never resurrect an enabled `previousConfig`.
                let rollbackTarget: HodorConfig
                if previousConfig.enabled && (self.lastKnownValidConfig?.enabled == false || outcome.configResetCommitted) {
                    rollbackTarget = self.disabledConfigPreservingCachedThresholds(now: self.nowProvider()).config
                } else {
                    rollbackTarget = previousConfig
                }
                self.compensateFailedEnableOnWorkQueue(previousConfig: rollbackTarget)
                completion(false, reason)
                return
            }

            if !outcome.succeeded {
                completion(false, outcome.errorMessage ?? self.state.lastError ?? "Reconciliation failed")
                return
            }
            completion(true, nil)
        }
    }

    /// Complete compensating transaction for any failed or post-commit-failed enable (P0-R4-01, P0-R4-02, P1-01).
    private func compensateFailedEnableOnWorkQueue(previousConfig: HodorConfig) {
        var rollbackConfigSaved = false
        do {
            try self.store.saveConfig(previousConfig)
            self.lastKnownValidConfig = previousConfig
            self.pendingRollbackConfig = nil
            rollbackConfigSaved = true
        } catch {
            if (error as? PostCommitError)?.isPostCommitFailure == true {
                // Primary config.json already contains `previousConfig` on disk (P1-01).
                self.lastKnownValidConfig = previousConfig
                self.pendingRollbackConfig = nil
                rollbackConfigSaved = true
            }
            HodorLog.store.error("Failed to roll back config.json after rejected enable: \(error.localizedDescription, privacy: .public)")
        }

        if !rollbackConfigSaved {
            if previousConfig.enabled {
                // P1-01: Preserve original active-session config rollback intent in memory so in-process
                // retries restore the original deadline/preset, AND persist a fail-closed crash guard
                // on disk so a daemon restart before rollback succeeds cannot activate the rejected config.
                self.pendingRollbackConfig = previousConfig
                self.lastKnownValidConfig = previousConfig
                self.persistRollbackCrashGuardOnWorkQueue()
            } else {
                self.state.pendingConfigReset = true
                self.state.pendingIntentUncommitted = true
                if self.state.ownedByHodor && self.state.pendingRestoreTarget == nil {
                    // Always pair ownedByHodor + pendingConfigReset with pendingRestoreTarget so invariants hold (P0-R4-01).
                    self.state.pendingRestoreTarget = self.state.originalDisableSleep ?? false
                    self.state.pendingIntentUncommitted = true
                }
            }
        } else if !previousConfig.enabled {
            if self.state.ownedByHodor && self.state.pendingRestoreTarget == nil {
                self.state.pendingRestoreTarget = self.state.originalDisableSleep ?? false
                self.state.pendingIntentUncommitted = true
            }
        }

        let compOutcome = self.reconcileOnWorkQueue(lidChanged: false)
        if !compOutcome.succeeded
            || self.pendingRollbackConfig != nil
            || self.rollbackCrashGuardOnDisk
            || self.state.pendingRestoreTarget != nil
            || self.state.pendingConfigReset
            || self.state.pendingIntentUncommitted {
            self.scheduleRetryTimerOnWorkQueue()
        }
    }

    private func stateStampedWithRollbackGuardIfNeeded(_ baseState: PersistedState) -> PersistedState {
        guard self.pendingRollbackConfig != nil else { return baseState }
        var guarded = baseState
        guarded.pendingConfigReset = true
        if guarded.ownedByHodor && guarded.pendingRestoreTarget == nil {
            guarded.pendingRestoreTarget = guarded.originalDisableSleep ?? false
        }
        return guarded
    }

    private func saveStateWithRollbackGuardOnWorkQueue(_ targetState: PersistedState) throws {
        let guarded = self.stateStampedWithRollbackGuardIfNeeded(targetState)
        do {
            try self.store.saveState(guarded)
            if self.pendingRollbackConfig != nil {
                self.rollbackCrashGuardOnDisk = true
            }
        } catch {
            if (error as? PostCommitError)?.isPostCommitFailure == true && self.pendingRollbackConfig != nil {
                self.rollbackCrashGuardOnDisk = true
            }
            throw error
        }
    }

    private func persistRollbackCrashGuardOnWorkQueue() {
        var crashGuard = self.stateStampedWithRollbackGuardIfNeeded(self.state)
        crashGuard.updatedAt = self.nowProvider()
        guard crashGuard.validateInvariants() == nil else { return }
        do {
            try self.store.saveState(crashGuard)
            self.rollbackCrashGuardOnDisk = true
        } catch {
            if (error as? PostCommitError)?.isPostCommitFailure == true {
                self.rollbackCrashGuardOnDisk = true
            }
        }
    }

    private func makeRollbackGuardedStoreOnWorkQueue() -> StateStoring {
        RollbackGuardedStateStore(
            base: self.store,
            transformState: { [weak self] targetState in
                guard let self else { return targetState }
                return self.stateStampedWithRollbackGuardIfNeeded(targetState)
            },
            onStatePersisted: { [weak self] in
                guard let self else { return }
                if self.pendingRollbackConfig != nil {
                    self.rollbackCrashGuardOnDisk = true
                }
            },
            onConfigResetCommitted: { [weak self] in
                guard let self else { return }
                self.pendingRollbackConfig = nil
                self.rollbackCrashGuardOnDisk = false
            }
        )
    }

    public func handleGetStatusData(completion: @escaping @Sendable (Data?) -> Void) {
        workQueue.async { [weak self] in
            guard let self else {
                completion(nil)
                return
            }
            completion(self.encodeCurrentStatusDataOnWorkQueue(knownActual: nil, knownConfig: nil, knownDisplay: nil))
        }
    }

    public func handleSetBatteryThresholds(
        low: Int,
        recovery: Int,
        completion: @escaping @Sendable (Bool, String?) -> Void
    ) {
        workQueue.async { [weak self] in
            guard let self else {
                completion(false, "Daemon deallocated")
                return
            }
            if self.isShuttingDownOnWorkQueue {
                completion(false, "Daemon is shutting down")
                return
            }
            if self.maintenanceMode {
                completion(false, "Daemon is in uninstall maintenance mode")
                return
            }
            if self.pendingRollbackConfig != nil {
                completion(false, "Cannot update thresholds while a config rollback is still pending")
                return
            }
            var cfg: HodorConfig
            switch self.store.loadConfigResult() {
            case .valid(let loaded):
                cfg = loaded
            case .missing:
                cfg = self.disabledConfigPreservingCachedThresholds(now: self.nowProvider()).config
            case .corrupt(let msg), .ioError(let msg):
                completion(false, "Cannot read existing config safely: \(msg)")
                return
            }
            cfg.lowBatteryThreshold = low
            cfg.recoveryBatteryThreshold = recovery
            cfg.updatedAt = self.nowProvider()
            do {
                try self.store.saveConfig(cfg)
                self.lastKnownValidConfig = cfg
            } catch {
                if (error as? PostCommitError)?.isPostCommitFailure == true {
                    // P1-01: Sync cache with already-committed primary config before reconciling.
                    self.lastKnownValidConfig = cfg
                    _ = self.reconcileOnWorkQueue(lidChanged: false)
                }
                completion(false, "Failed to save config: \(error.localizedDescription)")
                return
            }
            let outcome = self.reconcileOnWorkQueue(lidChanged: false)
            completion(outcome.succeeded, outcome.errorMessage)
        }
    }

    public func handleRestoreAndReset(completion: @escaping @Sendable (Bool, String?) -> Void) {
        workQueue.async { [weak self] in
            guard let self else {
                completion(false, "Daemon deallocated")
                return
            }
            if self.isShuttingDownOnWorkQueue {
                completion(false, "Daemon is shutting down")
                return
            }
            self.exitMaintenanceModeOnWorkQueue()
            self.pendingRollbackConfig = nil
            self.rollbackCrashGuardOnDisk = false
            let now = self.nowProvider()
            let target = self.state.pendingRestoreTarget ?? self.state.originalDisableSleep ?? false

            // Step 1 (P0-R2-04, P0-R3-04, P1-R3-06): Persist durable manual recovery intent BEFORE calling pmset.
            self.state.pendingRestoreTarget = target
            self.state.pendingConfigReset = true
            self.state.manualRecoveryInProgress = true
            self.state.pendingEmergencySleep = false
            self.state.pendingIntentUncommitted = false
            self.state.updatedAt = now
            do {
                try self.store.saveState(self.state)
                self.hadDurablePendingRestore = true
            } catch {
                let isPostCommit = (error as? PostCommitError)?.isPostCommitFailure ?? false
                self.state.pendingIntentUncommitted = !isPostCommit
                if isPostCommit {
                    self.hadDurablePendingRestore = true
                }
                let msg = "Failed to persist restore intent before pmset: \(error.localizedDescription)"
                HodorLog.store.error("\(msg, privacy: .public)")
                self.state.lastError = msg
                self.scheduleRetryTimerOnWorkQueue()
                self.broadcastStatusOnWorkQueue(knownActual: nil)
                completion(false, msg)
                return
            }

            // Step 2: Restore SleepDisabled via pmset with mandatory readback verification.
            do {
                try self.pmset.setSleepDisabled(target)
            } catch {
                let msg = "Failed to restore SleepDisabled=\(target ? 1 : 0): \(error.localizedDescription)"
                HodorLog.pmset.error("\(msg, privacy: .public)")
                self.state.lastError = msg
                self.state.updatedAt = now
                do {
                    try self.store.saveState(self.state)
                } catch let saveErr {
                    HodorLog.store.error("Failed to persist restore error state: \(saveErr.localizedDescription, privacy: .public)")
                }
                self.scheduleRetryTimerOnWorkQueue()
                self.broadcastStatusOnWorkQueue(knownActual: nil)
                completion(false, msg)
                return
            }

            // Step 3 (P1-05): Reset config.json while pendingConfigReset & manualRecoveryInProgress remain persisted.
            var cfg: HodorConfig
            switch self.store.loadConfigResult() {
            case .valid(let loaded):
                cfg = loaded
            case .missing:
                cfg = self.disabledConfigPreservingCachedThresholds(now: now).config
            case .corrupt, .ioError:
                cfg = self.lastKnownValidConfig ?? HodorConfig()
            }
            cfg.enabled = false
            cfg.deadline = nil
            cfg.untilUnplug = false
            cfg.sessionBootID = nil
            cfg.updatedAt = now
            var step3PostCommitError: String?
            do {
                try self.store.saveConfig(cfg)
                self.lastKnownValidConfig = cfg
            } catch {
                if (error as? PostCommitError)?.isPostCommitFailure == true {
                    // Primary config.json already contains disabled config; sync cache and proceed to Step 4 (P1-05).
                    self.lastKnownValidConfig = cfg
                    step3PostCommitError = "Restored SleepDisabled=\(target ? 1 : 0) and reset config, but post-commit sync failed: \(error.localizedDescription)"
                    HodorLog.store.warning("\(step3PostCommitError ?? "", privacy: .public)")
                } else {
                    let msg = "Restored SleepDisabled=\(target ? 1 : 0), but failed to reset config: \(error.localizedDescription)"
                    HodorLog.store.error("\(msg, privacy: .public)")
                    self.state.pendingRestoreTarget = nil
                    self.hadDurablePendingRestore = false
                    self.state.ownedByHodor = false
                    self.state.durableOwnershipEstablished = false
                    self.state.ownershipSyncPending = false
                    self.state.originalDisableSleep = nil
                    self.state.bootID = nil
                    self.state.pendingConfigReset = true
                    self.state.manualRecoveryInProgress = true
                    self.state.lastError = msg
                    self.state.updatedAt = now
                    do {
                        try self.store.saveState(self.state)
                        self.state.pendingIntentUncommitted = false
                    } catch let saveErr {
                        let isSavePostCommit = (saveErr as? PostCommitError)?.isPostCommitFailure ?? false
                        if !isSavePostCommit {
                            self.state.pendingIntentUncommitted = true
                        }
                        HodorLog.store.error("Failed to persist pendingConfigReset state: \(saveErr.localizedDescription, privacy: .public)")
                    }
                    self.scheduleRetryTimerOnWorkQueue()
                    self.broadcastStatusOnWorkQueue(knownActual: target)
                    completion(false, msg)
                    return
                }
            }

            // Step 4 (P1-R4-07, P1-05): Refresh live telemetry BEFORE re-evaluating safety latches.
            self.currentPower = self.simulatedPower ?? self.powerProvider()
            self.currentThermal = self.thermalProvider()

            let preservedLowBatt: Bool = {
                guard self.state.lowBatteryLatched else { return false }
                let recoveredByAC = self.currentPower.isValid && self.currentPower.onAC
                let recoveredByPct = self.currentPower.isValid && (self.currentPower.percent ?? -1) >= cfg.recoveryBatteryThreshold
                return !(recoveredByAC || recoveredByPct)
            }()
            let preservedThermal: Bool = {
                guard self.state.thermalLatched else { return false }
                return self.currentThermal != .nominal
            }()

            let cleanState = PersistedState(
                lowBatteryLatched: preservedLowBatt,
                thermalLatched: preservedThermal,
                lastError: step3PostCommitError,
                updatedAt: now
            )
            do {
                try self.store.saveState(cleanState)
                self.state = cleanState
                self.hadDurablePendingRestore = false
            } catch {
                let isPostCommit = (error as? PostCommitError)?.isPostCommitFailure ?? false
                let msg = "Restored SleepDisabled=\(target ? 1 : 0) and reset config, but failed to persist clean state: \(error.localizedDescription)"
                HodorLog.store.error("\(msg, privacy: .public)")
                if isPostCommit {
                    // Primary state.json on disk ALREADY contains cleanState (P1-05).
                    var syncedClean = cleanState
                    syncedClean.lastError = msg
                    self.state = syncedClean
                    self.hadDurablePendingRestore = false
                } else {
                    // Pre-commit failure: clear already-completed restore flags in memory and flag uncommitted retry (P1-05).
                    self.state = PersistedState(
                        lowBatteryLatched: preservedLowBatt,
                        thermalLatched: preservedThermal,
                        pendingIntentUncommitted: true,
                        lastError: msg,
                        updatedAt: now
                    )
                    self.hadDurablePendingRestore = false
                }
                self.scheduleRetryTimerOnWorkQueue()
                self.updateDeadlineTimerOnWorkQueue(for: cfg, reconcileStartNow: now)
                self.broadcastStatusOnWorkQueue(knownActual: target, knownConfig: cfg)
                completion(false, msg)
                return
            }

            if let postCommitErr = step3PostCommitError {
                self.scheduleRetryTimerOnWorkQueue()
                self.updateDeadlineTimerOnWorkQueue(for: cfg, reconcileStartNow: now)
                self.broadcastStatusOnWorkQueue(knownActual: target, knownConfig: cfg)
                completion(false, postCommitErr)
                return
            }

            self.cancelRetryTimerOnWorkQueue()
            self.updateDeadlineTimerOnWorkQueue(for: cfg, reconcileStartNow: now)
            self.broadcastStatusOnWorkQueue(knownActual: target, knownConfig: cfg)
            completion(true, nil)
        }
    }

    public func handlePrepareUninstall(completion: @escaping @Sendable (Bool, String?) -> Void) {
        workQueue.async { [weak self] in
            guard let self else {
                completion(false, "Daemon deallocated")
                return
            }
            if self.isShuttingDownOnWorkQueue {
                completion(false, "Daemon is shutting down")
                return
            }
            if self.state.recoveryRequired {
                completion(false, self.state.lastError ?? "Recovery required; run `sudo hodor restore` before uninstalling")
                return
            }

            self.enterMaintenanceModeOnWorkQueue()

            let outcome = self.reconcileOnWorkQueue(lidChanged: false)

            // P1-R4-08: Require a fresh, consistent verification from THIS preparation transaction.
            // Reject if current readback was unavailable (`nil`) or contradicted `uninstallVerifiedTarget`.
            let verifiedReady = outcome.succeeded
                && self.state.lastError == nil
                && !self.state.ownedByHodor
                && self.state.pendingRestoreTarget == nil
                && !self.state.pendingConfigReset
                && self.state.uninstallVerifiedTarget != nil
                && outcome.verifiedSleepDisabled == self.state.uninstallVerifiedTarget

            if !verifiedReady {
                self.exitMaintenanceModeOnWorkQueue()
                // P1-06: Re-reconcile after exiting maintenanceMode so deadlineTimer is restored.
                _ = self.reconcileOnWorkQueue(lidChanged: false)
                completion(false, outcome.errorMessage ?? self.state.lastError ?? "Failed to verify SleepDisabled during uninstall preparation")
                return
            }
            completion(true, nil)
        }
    }

    // MARK: - Maintenance Lease Helpers (workQueue only)

    private func enterMaintenanceModeOnWorkQueue() {
        maintenanceMode = true
        maintenanceLeaseTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + Self.maintenanceLeaseSeconds, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            HodorLog.daemon.notice("Uninstall maintenance lease expired; returning to normal operation")
            self.exitMaintenanceModeOnWorkQueue()
            // P1-06: Re-reconcile on lease expiration so deadlineTimer and active state resume cleanly.
            self.reconcileOnWorkQueue(lidChanged: false)
        }
        timer.resume()
        maintenanceLeaseTimer = timer
    }

    private func exitMaintenanceModeOnWorkQueue() {
        maintenanceMode = false
        maintenanceLeaseTimer?.cancel()
        maintenanceLeaseTimer = nil
    }

    // MARK: - Core Reconciliation (workQueue only)

    /// Builds a disabled fallback config when `config.json` is absent: preserves any previously
    /// cached custom safety thresholds while clearing prior session enablement/deadline/unplug/bootID
    /// so (a) custom recovery thresholds remain enforced under ENOSPC (P0-R9-01) and (b) a subsequent
    /// `.corrupt`/`.ioError` cannot resurrect a previously enabled session (P1-R9-01).
    private func disabledConfigPreservingCachedThresholds(now: Date) -> (config: HodorConfig, configUnavailable: Bool) {
        if var cached = lastKnownValidConfig {
            cached.enabled = false
            cached.deadline = nil
            cached.untilUnplug = false
            cached.sessionBootID = nil
            cached.updatedAt = now
            lastKnownValidConfig = cached
            return (cached, false)
        }
        return (HodorConfig(), true)
    }

    @discardableResult
    private func reconcileOnWorkQueue(lidChanged: Bool, allowFollowUp: Bool = true) -> ExecutionOutcome {
        let now = nowProvider()

        // P1-01: If a prior active-session rollback failed to write to disk, prioritize retrying it
        // before loading potentially rejected config.json contents.
        var rollbackConfigRetryFailed = false
        if let pendingRollback = pendingRollbackConfig {
            do {
                try store.saveConfig(pendingRollback)
                lastKnownValidConfig = pendingRollback
                pendingRollbackConfig = nil
            } catch {
                if (error as? PostCommitError)?.isPostCommitFailure == true {
                    lastKnownValidConfig = pendingRollback
                    pendingRollbackConfig = nil
                } else {
                    rollbackConfigRetryFailed = true
                    HodorLog.store.error("Retry of rolled-back config.json failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        if rollbackCrashGuardOnDisk && pendingRollbackConfig == nil {
            do {
                try store.saveState(state)
                rollbackCrashGuardOnDisk = false
            } catch {
                if (error as? PostCommitError)?.isPostCommitFailure == true {
                    rollbackCrashGuardOnDisk = false
                } else {
                    rollbackConfigRetryFailed = true
                }
            }
        }

        let configReadFailed: Bool
        let configUnavailable: Bool
        let config: HodorConfig
        if let pendingRollback = pendingRollbackConfig {
            config = pendingRollback
            configReadFailed = true
            configUnavailable = false
        } else {
            switch store.loadConfigResult() {
            case .valid(let loaded):
                config = loaded
                lastKnownValidConfig = loaded
                configReadFailed = false
                configUnavailable = false
            case .missing:
                // P0-R9-01 & P1-R9-01: Preserve cached safety thresholds while invalidating prior session
                // enablement; never pollute `lastKnownValidConfig` with a synthetic default when no cache exists.
                let fallback = disabledConfigPreservingCachedThresholds(now: now)
                config = fallback.config
                configReadFailed = false
                configUnavailable = fallback.configUnavailable
            case .corrupt(let msg), .ioError(let msg):
                // P1-R4-01: Preserve last verified config/deadline and schedule recovery retry on transient read failure.
                HodorLog.store.error("Transient config load failure: \(msg, privacy: .public)")
                config = lastKnownValidConfig ?? HodorConfig()
                configReadFailed = true
                configUnavailable = (lastKnownValidConfig == nil)
            }
        }

        let display = displayProbe()
        let actual = pmset.readSleepDisabled()
        let bootID = bootIDProvider()
        let hadPendingWork = (state.pendingRestoreTarget != nil || state.pendingConfigReset)

        let inputs = ReconcileInputs(
            config: config,
            lid: currentLid,
            lidChanged: lidChanged,
            power: currentPower,
            display: display,
            thermal: currentThermal,
            sleepDisabledActual: actual,
            currentBootID: bootID,
            maintenanceMode: maintenanceMode,
            configUnavailable: configUnavailable
        )

        let result = Reconciler.reconcile(state: state, inputs: inputs, now: now)
        let guardedStore = makeRollbackGuardedStoreOnWorkQueue()
        let outcome = ReconcileExecutor.execute(
            currentState: state,
            result: result,
            store: guardedStore,
            power: pmset,
            initialActual: actual,
            now: now,
            fallbackResetConfig: lastKnownValidConfig,
            canExecuteEmergencySleep: { [weak self] in
                // P1-R4-11: Revalidate live lid, power, thermal & session eligibility immediately before sleepnow.
                guard let self else { return false }
                guard !self.maintenanceMode else { return false }
                let liveLid = self.lidProvider()
                guard liveLid == .closed else { return false }
                let livePower = self.simulatedPower ?? self.powerProvider()
                let liveThermal = self.thermalProvider()
                let liveNow = self.nowProvider()

                let liveCfg: HodorConfig
                if let pendingRollback = self.pendingRollbackConfig {
                    liveCfg = pendingRollback
                } else {
                    switch self.store.loadConfigResult() {
                    case .valid(let c): liveCfg = c
                    case .missing:
                        _ = self.disabledConfigPreservingCachedThresholds(now: liveNow)
                        return false
                    case .corrupt, .ioError: liveCfg = self.lastKnownValidConfig ?? config
                    }
                }
                guard liveCfg.enabled else { return false }
                if let dl = liveCfg.deadline, liveNow >= dl { return false }
                if liveCfg.untilUnplug && livePower.isValid && !livePower.onAC { return false }

                let lowBattLatched = self.state.lowBatteryLatched || result.nextState.lowBatteryLatched
                let thermalLatched = self.state.thermalLatched || result.nextState.thermalLatched
                let stillLowBatt: Bool = {
                    if lowBattLatched {
                        let recoveredAC = livePower.isValid && livePower.onAC
                        let recoveredPct = livePower.isValid && (livePower.percent ?? -1) >= liveCfg.recoveryBatteryThreshold
                        return !(recoveredAC || recoveredPct)
                    }
                    return livePower.isValid && !livePower.onAC && (livePower.percent ?? 100) <= liveCfg.lowBatteryThreshold
                }()
                let stillThermal: Bool = {
                    if thermalLatched {
                        return liveThermal != .nominal
                    }
                    return liveThermal == .serious || liveThermal == .critical
                }()
                return stillLowBatt || stillThermal
            },
            canExecuteDisplaySleep: { [weak self] in
                // P1-04: Revalidate live lid-closed and built-in-only display state right before displaysleepnow.
                guard let self else { return false }
                return self.lidProvider() == .closed && self.displayProbe() == .noExternal
            }
        )
        self.state = outcome.finalState
        if self.state.pendingRestoreTarget != nil && !self.state.pendingIntentUncommitted {
            self.hadDurablePendingRestore = true
        } else if self.state.pendingRestoreTarget == nil {
            self.hadDurablePendingRestore = false
        }

        if outcome.configResetCommitted {
            // P1-R6-02: Synchronize cached config immediately after committed reset so stale cache cannot re-enable.
            pendingRollbackConfig = nil
            rollbackCrashGuardOnDisk = false
        } else if pendingRollbackConfig != nil {
            // Re-assert fail-closed crash guard on disk in case ReconcileExecutor wrote state.json during this pass.
            persistRollbackCrashGuardOnWorkQueue()
        }

        if outcome.configResetCommitted, var resetCache = lastKnownValidConfig {
            // P1-R10-01 & M-R9-01: Only update an existing verified cache; never promote a synthetic
            // default fallback config into `lastKnownValidConfig` when no cache existed.
            resetCache.enabled = false
            resetCache.deadline = nil
            resetCache.untilUnplug = false
            resetCache.sessionBootID = nil
            resetCache.updatedAt = now
            lastKnownValidConfig = resetCache
        }

        // P2-01: Only perform a second config disk read when `.resetConfigToDisabled` actually mutated config.json.
        let configRefreshFailed: Bool
        let refreshedConfig: HodorConfig
        if outcome.configResetCommitted {
            switch store.loadConfigResult() {
            case .valid(let loaded):
                refreshedConfig = loaded
                lastKnownValidConfig = loaded
                configRefreshFailed = false
            case .missing:
                // M-R9-01: Preserve cached thresholds in disabled form without synthesizing a valid cache.
                refreshedConfig = disabledConfigPreservingCachedThresholds(now: now).config
                configRefreshFailed = false
            case .corrupt(let msg), .ioError(let msg):
                HodorLog.store.error("Post-reconcile config refresh failed (preserving deadline): \(msg, privacy: .public)")
                refreshedConfig = lastKnownValidConfig ?? config
                configRefreshFailed = true
            }
        } else {
            refreshedConfig = config
            configRefreshFailed = configReadFailed
        }

        let hasOutstandingRecovery = outcome.needsRetry
            || configReadFailed
            || configRefreshFailed
            || rollbackConfigRetryFailed
            || pendingRollbackConfig != nil
            || rollbackCrashGuardOnDisk
            || state.pendingRestoreTarget != nil
            || state.pendingConfigReset
            || state.pendingEmergencySleep
            || state.pendingIntentUncommitted
            || state.ownershipSyncPending

        // P1-06: Decide retry timer AFTER config refresh so exponential backoff is not reset on refresh failures.
        if hasOutstandingRecovery {
            scheduleRetryTimerOnWorkQueue()
        } else {
            cancelRetryTimerOnWorkQueue()
        }

        updateDeadlineTimerOnWorkQueue(for: refreshedConfig, reconcileStartNow: now)

        // P1-R4-03: If a pending restoration just completed cleanly while the session remains enabled and eligible
        // (e.g., AC reconnected during retry), immediately run one follow-up reconciliation to re-acquire the hold.
        if allowFollowUp
            && hadPendingWork
            && outcome.succeeded
            && !hasOutstandingRecovery
            && !configRefreshFailed
            && !outcome.configResetCommitted
            && !state.ownedByHodor
            && !state.recoveryRequired
            && !maintenanceMode
            && refreshedConfig.enabled
            && !state.lowBatteryLatched
            && !state.thermalLatched {
            return reconcileOnWorkQueue(lidChanged: false, allowFollowUp: false)
        }

        // P1-R4-09 & P2-01: Reuse verified actual, config, and display without extra disk/subprocess I/O.
        // Never fall back to pre-execution `actual` if a write failed (`outcome.succeeded == false`).
        let broadcastActual: Bool? = outcome.succeeded ? (outcome.verifiedSleepDisabled ?? actual) : outcome.verifiedSleepDisabled
        broadcastStatusOnWorkQueue(
            knownActual: broadcastActual,
            knownConfig: refreshedConfig,
            knownDisplay: display
        )
        return outcome
    }

    private func updateDeadlineTimerOnWorkQueue(for config: HodorConfig, reconcileStartNow: Date) {
        deadlineTimer?.cancel()
        deadlineTimer = nil

        // P1-06: Do not arm deadline timer or spin retry timer while in recoveryRequired or maintenanceMode.
        guard !maintenanceMode, !state.recoveryRequired, config.enabled, let deadline = config.deadline else { return }
        let rawInterval = deadline.timeIntervalSince(nowProvider())
        if rawInterval <= 0 {
            // Only schedule retry if the deadline crossed expiration DURING this reconcile (P1-06).
            if deadline > reconcileStartNow, retryTimer == nil {
                scheduleRetryTimerOnWorkQueue()
            }
            return
        }

        let interval = min(rawInterval, Self.maxDeadlineTimerInterval)
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(wallDeadline: .now() + interval, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            HodorLog.daemon.notice("Hold timer expired; reconciling")
            self.reconcileOnWorkQueue(lidChanged: false)
        }
        timer.resume()
        self.deadlineTimer = timer
    }

    private func scheduleRetryTimerOnWorkQueue() {
        guard retryTimer == nil else { return }
        let delay = retryBackoffSeconds
        retryBackoffSeconds = min(retryBackoffSeconds * 2.0, 30.0)

        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + delay, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.retryTimer?.cancel()
            self.retryTimer = nil
            HodorLog.daemon.notice("Executing scheduled recovery retry")
            self.reconcileOnWorkQueue(lidChanged: false)
        }
        timer.resume()
        self.retryTimer = timer
    }

    private func cancelRetryTimerOnWorkQueue() {
        retryTimer?.cancel()
        retryTimer = nil
        retryBackoffSeconds = 2.0
    }

    private func encodeCurrentStatusDataOnWorkQueue(
        knownActual: Bool?,
        knownConfig: HodorConfig?,
        knownDisplay: DisplayPresence?
    ) -> Data? {
        let cfg: HodorConfig
        if let knownConfig {
            cfg = knownConfig
        } else if let pendingRollback = pendingRollbackConfig {
            cfg = pendingRollback
        } else {
            switch store.loadConfigResult() {
            case .valid(let loaded):
                cfg = loaded
                lastKnownValidConfig = loaded
            case .missing:
                // P1-R12-01: Invalidate any cached enabled session on confirmed absence while
                // preserving cached custom safety thresholds in the reported status snapshot.
                cfg = disabledConfigPreservingCachedThresholds(now: nowProvider()).config
            case .corrupt, .ioError:
                cfg = lastKnownValidConfig ?? HodorConfig()
            }
        }
        let actual = knownActual ?? pmset.readSleepDisabled()
        let display = knownDisplay ?? displayProbe()
        let snapshot = HodorStatusSnapshot(
            daemonPID: getpid(),
            daemonVersion: HodorVersion.marketingVersion,
            daemonBuild: HodorVersion.buildNumber,
            daemonBinarySHA256: daemonBinarySHA256,
            desiredEnabled: cfg.enabled,
            ownedByHodor: state.ownedByHodor,
            sleepDisabledActual: actual,
            originalDisableSleep: state.originalDisableSleep,
            lid: currentLid,
            power: currentPower,
            display: display,
            thermal: currentThermal,
            lowBatteryLatched: state.lowBatteryLatched,
            thermalLatched: state.thermalLatched,
            recoveryRequired: state.recoveryRequired,
            pendingRestore: state.pendingRestoreTarget != nil,
            pendingConfigReset: state.pendingConfigReset,
            pendingEmergencySleep: state.pendingEmergencySleep,
            maintenanceMode: maintenanceMode,
            lowBatteryThreshold: cfg.lowBatteryThreshold,
            recoveryBatteryThreshold: cfg.recoveryBatteryThreshold,
            deadline: cfg.deadline,
            untilUnplug: cfg.untilUnplug,
            lastError: state.lastError
        )
        let enc = HodorJSONCoding.makeEncoder()
        return try? enc.encode(snapshot)
    }

    private func broadcastStatusOnWorkQueue(
        knownActual: Bool?,
        knownConfig: HodorConfig? = nil,
        knownDisplay: DisplayPresence? = nil
    ) {
        // P2-01: Skip JSON encoding and display/pmset probes when no XPC observer is attached.
        guard let server = xpcServer, server.hasObservers else { return }
        if let data = encodeCurrentStatusDataOnWorkQueue(
            knownActual: knownActual,
            knownConfig: knownConfig,
            knownDisplay: knownDisplay
        ) {
            server.broadcastStatus(data)
        }
    }

    // MARK: - Testing Hooks (Production Orchestration Verification)

    public func setTelemetryForTesting(lid: LidState? = nil, power: PowerSnapshot? = nil, thermal: ThermalLevel? = nil) {
        workQueue.sync {
            if let lid { self.currentLid = lid }
            if let power { self.currentPower = power }
            if let thermal { self.currentThermal = thermal }
        }
    }

    @discardableResult
    public func reconcileNowForTesting(lidChanged: Bool = false) -> ExecutionOutcome {
        workQueue.sync {
            self.reconcileOnWorkQueue(lidChanged: lidChanged)
        }
    }

    public func currentStateForTesting() -> (state: PersistedState, hasDeadlineTimer: Bool, hasRetryTimer: Bool, maintenanceMode: Bool) {
        workQueue.sync {
            (self.state, self.deadlineTimer != nil, self.retryTimer != nil, self.maintenanceMode)
        }
    }

    public func performGracefulShutdownCleanupForTesting() {
        workQueue.sync {
            self.performShutdownCleanupOnWorkQueue()
        }
    }

    // MARK: - Signals & Graceful Shutdown

    private func setupSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        signal(SIGHUP, SIG_IGN)

        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSrc.setEventHandler { [weak self] in self?.shutdownGracefully(reason: "SIGTERM") }
        termSrc.resume()

        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSrc.setEventHandler { [weak self] in self?.shutdownGracefully(reason: "SIGINT") }
        intSrc.resume()

        let hupSrc = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .main)
        hupSrc.setEventHandler { [weak self] in
            guard let self else { return }
            HodorLog.daemon.notice("Received SIGHUP; reloading config and reconciling")
            self.workQueue.async {
                self.reconcileOnWorkQueue(lidChanged: false)
            }
        }
        hupSrc.resume()

        signalSources = [termSrc, intSrc, hupSrc]
    }

    private func shutdownGracefully(reason: String) {
        // P0-05: Main-thread idempotency guard + immediate signal source cancellation to prevent re-entrancy.
        guard !isShuttingDown else { return }
        isShuttingDown = true
        for src in signalSources {
            src.cancel()
        }
        signalSources.removeAll()

        HodorLog.daemon.notice("Received \(reason, privacy: .public); restoring and exiting")
        clamshellMonitor?.stop()
        powerMonitor?.stop()
        if let obs = thermalObserver {
            NotificationCenter.default.removeObserver(obs)
            thermalObserver = nil
        }
        if let obs = clockObserver {
            NotificationCenter.default.removeObserver(obs)
            clockObserver = nil
        }

        let serverToStop: XPCServer? = workQueue.sync {
            let s = self.xpcServer
            self.xpcServer = nil
            return s
        }
        serverToStop?.stop()

        workQueue.sync {
            self.performShutdownCleanupOnWorkQueue()
        }
        daemonLockLease?.release()
        daemonLockLease = nil
        exit(0)
    }

    private func performShutdownCleanupOnWorkQueue() {
        self.isShuttingDownOnWorkQueue = true
        self.deadlineTimer?.cancel()
        self.deadlineTimer = nil
        self.retryTimer?.cancel()
        self.retryTimer = nil
        self.maintenanceLeaseTimer?.cancel()
        self.maintenanceLeaseTimer = nil

        // P1-01: If an active-session config rollback is still pending on shutdown, attempt to commit it first.
        // If it still fails, keep `pendingRollbackConfig` set so every shutdown state save preserves
        // `pendingConfigReset=true` on disk (preventing rejected config re-activation on same-boot restart).
        if let pendingRollback = self.pendingRollbackConfig {
            do {
                try self.store.saveConfig(pendingRollback)
                self.lastKnownValidConfig = pendingRollback
                self.pendingRollbackConfig = nil
                self.rollbackCrashGuardOnDisk = false
            } catch {
                if (error as? PostCommitError)?.isPostCommitFailure == true {
                    self.lastKnownValidConfig = pendingRollback
                    self.pendingRollbackConfig = nil
                    self.rollbackCrashGuardOnDisk = false
                } else {
                    HodorLog.store.error("Failed to commit pending rollback config on shutdown; preserving pendingConfigReset guard: \(error.localizedDescription, privacy: .public)")
                }
            }
        }

        if self.state.ownedByHodor || self.state.pendingRestoreTarget != nil {
            let restoreTarget = self.state.pendingRestoreTarget ?? self.state.originalDisableSleep ?? false
            let hadPriorDurablePendingRestore = self.hadDurablePendingRestore
                || (self.state.pendingRestoreTarget != nil && !self.state.pendingIntentUncommitted)
            self.state.pendingRestoreTarget = restoreTarget
            self.state.updatedAt = self.nowProvider()
            var intentPersisted = true
            do {
                try self.saveStateWithRollbackGuardOnWorkQueue(self.state)
                self.state.pendingIntentUncommitted = false
                self.hadDurablePendingRestore = true
            } catch {
                let isPostCommit = (error as? PostCommitError)?.isPostCommitFailure ?? false
                intentPersisted = isPostCommit
                if isPostCommit {
                    self.state.pendingIntentUncommitted = false
                    self.hadDurablePendingRestore = true
                } else {
                    self.state.pendingIntentUncommitted = true
                }
                HodorLog.store.error("Failed to persist pendingRestoreTarget on shutdown: \(error.localizedDescription, privacy: .public)")
            }

            if intentPersisted || self.state.durableOwnershipEstablished || hadPriorDurablePendingRestore {
                do {
                    try self.pmset.setSleepDisabled(restoreTarget)
                    self.state.ownedByHodor = false
                    self.state.durableOwnershipEstablished = false
                    self.state.ownershipSyncPending = false
                    self.state.originalDisableSleep = nil
                    self.state.bootID = nil
                    self.state.pendingRestoreTarget = nil
                    self.state.pendingEmergencySleep = false
                    self.state.pendingIntentUncommitted = false
                    self.hadDurablePendingRestore = false
                    if !self.state.recoveryRequired {
                        self.state.lastError = nil
                    }
                    self.state.updatedAt = self.nowProvider()
                    do {
                        try self.saveStateWithRollbackGuardOnWorkQueue(self.state)
                    } catch {
                        HodorLog.store.error("Restored SleepDisabled=\(restoreTarget ? 1 : 0) on exit, but failed to persist cleared state: \(error.localizedDescription, privacy: .public)")
                    }
                    HodorLog.daemon.notice("Restored SleepDisabled=\(restoreTarget ? 1 : 0) on exit")
                } catch {
                    self.state.lastError = "Shutdown restore failed: \(error.localizedDescription)"
                    self.state.updatedAt = self.nowProvider()
                    do {
                        try self.saveStateWithRollbackGuardOnWorkQueue(self.state)
                    } catch let saveErr {
                        HodorLog.store.error("Failed to persist shutdown restore error state: \(saveErr.localizedDescription, privacy: .public)")
                    }
                    HodorLog.daemon.error("Failed to restore SleepDisabled on exit (pendingRestore preserved): \(error.localizedDescription, privacy: .public)")
                }
            }
        } else if self.pendingRollbackConfig != nil {
            self.persistRollbackCrashGuardOnWorkQueue()
        }
    }
}

/// Controlled `StateStoring` adapter that enforces the fail-closed rollback crash guard on every
/// intermediate `saveState` call while an active-session config rollback remains unresolved (P1-01).
private struct RollbackGuardedStateStore: StateStoring, @unchecked Sendable {
    let base: DaemonStateStoring
    let transformState: (PersistedState) -> PersistedState
    let onStatePersisted: () -> Void
    let onConfigResetCommitted: () -> Void

    func saveState(_ state: PersistedState) throws {
        let guarded = transformState(state)
        do {
            try base.saveState(guarded)
            onStatePersisted()
        } catch {
            if (error as? PostCommitError)?.isPostCommitFailure == true {
                onStatePersisted()
            }
            throw error
        }
    }

    func loadConfig() -> HodorConfig {
        base.loadConfig()
    }

    func loadConfigResult() -> ConfigLoadResult {
        base.loadConfigResult()
    }

    func saveConfig(_ config: HodorConfig) throws {
        do {
            try base.saveConfig(config)
            if !config.enabled {
                onConfigResetCommitted()
            }
        } catch {
            if (error as? PostCommitError)?.isPostCommitFailure == true && !config.enabled {
                onConfigResetCommitted()
            }
            throw error
        }
    }
}
