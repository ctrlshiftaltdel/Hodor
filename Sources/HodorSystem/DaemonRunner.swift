import CoreFoundation
import Darwin
import Foundation
import HodorCore

/// Main lifecycle coordinator for the privileged Hodor LaunchDaemon.
///
/// Concurrency & Responsiveness Architecture (P0-R2-01, P1-04):
/// - The main thread runs `CFRunLoopRun()`, pumping both `CFRunLoopGetMain()` (required for
///   `IOPSNotificationCreateRunLoopSource`) AND `DispatchQueue.main` (used by IOKit ports and signals)
///   without ever blocking on `pmset` subprocesses.
/// - `workQueue` (dedicated serial queue) owns all mutable state (`state`, `lastKnownValidConfig`,
///   timers, `maintenanceMode`) and executes `ReconcileExecutor` + `PmsetClient` synchronously in order.
public final class DaemonRunner: XPCCommandHandling, @unchecked Sendable {
    private static let maintenanceLeaseSeconds: TimeInterval = 300.0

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
    private var currentLid: LidState = .unknown
    private var currentPower: PowerSnapshot = PowerSnapshot(onAC: false, percent: nil, isValid: false)
    private var currentThermal: ThermalLevel = .nominal
    private var maintenanceMode: Bool = false
    private var maintenanceLeaseTimer: DispatchSourceTimer?
    private var deadlineTimer: DispatchSourceTimer?
    private var retryTimer: DispatchSourceTimer?
    private var retryBackoffSeconds: TimeInterval = 2.0

    // Main-runloop / lifecycle handles:
    private var daemonLockLease: DaemonLockHandle?
    private var clamshellMonitor: ClamshellMonitor?
    private var powerMonitor: PowerSourceMonitor?
    private var xpcServer: XPCServer?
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

        let powerMon = PowerSourceMonitor { [weak self] snapshot in
            guard let self else { return }
            self.workQueue.async {
                self.currentPower = self.simulatedPower ?? snapshot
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
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: processInfo,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            let nextThermal = self.thermalProvider()
            self.workQueue.async {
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

        let xpc = XPCServer(handler: self)
        xpc.start()
        self.xpcServer = xpc

        // Initial synchronous telemetry capture & reconciliation on workQueue.
        workQueue.async { [weak self] in
            guard let self else { return }
            self.currentLid = self.lidProvider()
            self.currentPower = self.simulatedPower ?? self.powerProvider()
            self.currentThermal = self.thermalProvider()

            HodorLog.daemon.notice(
                "Hodor daemon started (pid=\(getpid()), lid=\(self.currentLid.rawValue, privacy: .public), thermal=\(self.currentThermal.rawValue, privacy: .public), bootID=\(self.bootIDProvider() ?? "nil", privacy: .public))"
            )
            self.reconcileOnWorkQueue(lidChanged: false)
        }

        // Pump CFRunLoopGetMain() so IOPSNotificationCreateRunLoopSource AND DispatchQueue.main both fire (P0-R2-01).
        while true {
            CFRunLoopRun()
        }
    }

    public func loadInitialStateOnWorkQueue() {
        workQueue.sync {
            switch store.loadStateResult() {
            case .valid(var loaded):
                loaded.durableOwnershipEstablished = loaded.ownedByHodor
                self.state = loaded
            case .missing:
                self.state = PersistedState()
            case .corrupt(let msg), .ioError(let msg):
                HodorLog.store.error("Recovery state load failed: \(msg, privacy: .public)")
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
            switch self.store.loadConfigResult() {
            case .valid(let loaded):
                config = loaded
            case .missing, .corrupt, .ioError:
                config = self.lastKnownValidConfig ?? HodorConfig(enabled: true)
            }

            if self.state.ownedByHodor && self.state.pendingRestoreTarget == nil {
                self.state.pendingRestoreTarget = self.state.originalDisableSleep ?? false
            }
            if self.state.ownedByHodor || config.enabled {
                self.state.pendingConfigReset = true
            }
            self.state.pendingEmergencySleep = false
            self.state.pendingIntentUncommitted = true

            // Pass nil bootID so Reconciler executes the boot-independent recovery transaction.
            let inputs = ReconcileInputs(
                config: config,
                lid: self.currentLid,
                lidChanged: false,
                power: self.currentPower,
                display: .unknown,
                thermal: self.currentThermal,
                sleepDisabledActual: nil,
                currentBootID: nil,
                maintenanceMode: false
            )
            let result = Reconciler.reconcile(state: self.state, inputs: inputs, now: now)
            let outcome = ReconcileExecutor.execute(
                currentState: self.state,
                result: result,
                store: self.store,
                power: self.pmset,
                now: now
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
            if enabled && (self.state.pendingRestoreTarget != nil || self.state.pendingConfigReset) {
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
                previousConfig = HodorConfig()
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
            } catch {
                let isPostCommit = (error as? PostCommitError)?.isPostCommitFailure ?? false
                if isPostCommit {
                    if enabled {
                        // P0-R4-02: Route post-commit enable failure through verified compensation so a rejected
                        // enable can NEVER activate or leave SleepDisabled=1 on disk.
                        self.compensateFailedEnableOnWorkQueue(previousConfig: previousConfig)
                    } else {
                        // P1-R6-02: Primary config.json already holds enabled=false; sync cache before reconciling.
                        self.lastKnownValidConfig = cfg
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

                // P0-R4-01: Run complete compensating transaction (both restore target AND config reset).
                self.compensateFailedEnableOnWorkQueue(previousConfig: previousConfig)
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

    /// Complete compensating transaction for any failed or post-commit-failed enable (P0-R4-01, P0-R4-02).
    private func compensateFailedEnableOnWorkQueue(previousConfig: HodorConfig) {
        var rollbackConfigSaved = false
        do {
            try self.store.saveConfig(previousConfig)
            self.lastKnownValidConfig = previousConfig
            rollbackConfigSaved = true
        } catch {
            HodorLog.store.error("Failed to roll back config.json after rejected enable: \(error.localizedDescription, privacy: .public)")
        }

        if !previousConfig.enabled {
            if !rollbackConfigSaved {
                self.state.pendingConfigReset = true
                self.state.pendingIntentUncommitted = true
            }
            if self.state.ownedByHodor && self.state.pendingRestoreTarget == nil {
                // Always pair ownedByHodor + pendingConfigReset with pendingRestoreTarget so invariants hold (P0-R4-01).
                self.state.pendingRestoreTarget = self.state.originalDisableSleep ?? false
                self.state.pendingIntentUncommitted = true
            }
        }

        let compOutcome = self.reconcileOnWorkQueue(lidChanged: false)
        if !compOutcome.succeeded
            || self.state.pendingRestoreTarget != nil
            || self.state.pendingConfigReset
            || self.state.pendingIntentUncommitted {
            self.scheduleRetryTimerOnWorkQueue()
        }
    }

    public func handleGetStatusData(completion: @escaping @Sendable (Data?) -> Void) {
        workQueue.async { [weak self] in
            guard let self else {
                completion(nil)
                return
            }
            completion(self.encodeCurrentStatusDataOnWorkQueue(knownActual: nil))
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
            if self.maintenanceMode {
                completion(false, "Daemon is in uninstall maintenance mode")
                return
            }
            var cfg: HodorConfig
            switch self.store.loadConfigResult() {
            case .valid(let loaded):
                cfg = loaded
            case .missing:
                cfg = HodorConfig()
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
            self.exitMaintenanceModeOnWorkQueue()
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
            } catch {
                let isPostCommit = (error as? PostCommitError)?.isPostCommitFailure ?? false
                self.state.pendingIntentUncommitted = !isPostCommit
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

            // Step 3: Reset config.json while pendingConfigReset & manualRecoveryInProgress remain persisted.
            var cfg: HodorConfig
            switch self.store.loadConfigResult() {
            case .valid(let loaded):
                cfg = loaded
            case .missing, .corrupt, .ioError:
                cfg = self.lastKnownValidConfig ?? HodorConfig()
            }
            cfg.enabled = false
            cfg.deadline = nil
            cfg.untilUnplug = false
            cfg.sessionBootID = nil
            cfg.updatedAt = now
            do {
                try self.store.saveConfig(cfg)
                self.lastKnownValidConfig = cfg
            } catch {
                let msg = "Restored SleepDisabled=\(target ? 1 : 0), but failed to reset config: \(error.localizedDescription)"
                HodorLog.store.error("\(msg, privacy: .public)")
                self.state.pendingRestoreTarget = nil
                self.state.ownedByHodor = false
                self.state.durableOwnershipEstablished = false
                self.state.originalDisableSleep = nil
                self.state.bootID = nil
                self.state.pendingConfigReset = true
                self.state.manualRecoveryInProgress = true
                self.state.lastError = msg
                self.state.updatedAt = now
                do {
                    try self.store.saveState(self.state)
                } catch let saveErr {
                    HodorLog.store.error("Failed to persist pendingConfigReset state: \(saveErr.localizedDescription, privacy: .public)")
                }
                self.scheduleRetryTimerOnWorkQueue()
                self.broadcastStatusOnWorkQueue(knownActual: target)
                completion(false, msg)
                return
            }

            // Step 4 (P1-R4-07): Preserve valid safety latches through manual recovery and re-evaluate
            // their release conditions against CURRENT telemetry so hysteresis is never bypassed prematurely.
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
                updatedAt: now
            )
            do {
                try self.store.saveState(cleanState)
                self.state = cleanState
            } catch {
                let msg = "Restored SleepDisabled=\(target ? 1 : 0) and reset config, but failed to persist clean state: \(error.localizedDescription)"
                HodorLog.store.error("\(msg, privacy: .public)")
                self.state.lastError = msg
                self.scheduleRetryTimerOnWorkQueue()
                self.broadcastStatusOnWorkQueue(knownActual: target)
                completion(false, msg)
                return
            }

            self.cancelRetryTimerOnWorkQueue()
            self.updateDeadlineTimerOnWorkQueue(for: cfg)
            self.broadcastStatusOnWorkQueue(knownActual: target)
            completion(true, nil)
        }
    }

    public func handlePrepareUninstall(completion: @escaping @Sendable (Bool, String?) -> Void) {
        workQueue.async { [weak self] in
            guard let self else {
                completion(false, "Daemon deallocated")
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
                self.broadcastStatusOnWorkQueue(knownActual: outcome.verifiedSleepDisabled)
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
            self.broadcastStatusOnWorkQueue(knownActual: nil)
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

    @discardableResult
    private func reconcileOnWorkQueue(lidChanged: Bool, allowFollowUp: Bool = true) -> ExecutionOutcome {
        let now = nowProvider()
        let configReadFailed: Bool
        let config: HodorConfig
        switch store.loadConfigResult() {
        case .valid(let loaded):
            config = loaded
            lastKnownValidConfig = loaded
            configReadFailed = false
        case .missing:
            config = HodorConfig()
            lastKnownValidConfig = config
            configReadFailed = false
        case .corrupt(let msg), .ioError(let msg):
            // P1-R4-01: Preserve last verified config/deadline and schedule recovery retry on transient read failure.
            HodorLog.store.error("Transient config load failure: \(msg, privacy: .public)")
            config = lastKnownValidConfig ?? HodorConfig()
            configReadFailed = true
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
            maintenanceMode: maintenanceMode
        )

        let result = Reconciler.reconcile(state: state, inputs: inputs, now: now)
        let outcome = ReconcileExecutor.execute(
            currentState: state,
            result: result,
            store: store,
            power: pmset,
            initialActual: actual,
            now: now,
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
                switch self.store.loadConfigResult() {
                case .valid(let c): liveCfg = c
                case .missing: return false
                case .corrupt, .ioError: liveCfg = self.lastKnownValidConfig ?? config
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
            }
        )
        self.state = outcome.finalState
        if outcome.configResetCommitted {
            // P1-R6-02: Synchronize cached config immediately after committed reset so stale cache cannot re-enable.
            var resetCache = lastKnownValidConfig ?? config
            resetCache.enabled = false
            resetCache.deadline = nil
            resetCache.untilUnplug = false
            resetCache.sessionBootID = nil
            resetCache.updatedAt = now
            lastKnownValidConfig = resetCache
        }

        let hasOutstandingRecovery = outcome.needsRetry
            || configReadFailed
            || state.pendingRestoreTarget != nil
            || state.pendingConfigReset
            || state.pendingEmergencySleep
            || state.pendingIntentUncommitted

        if hasOutstandingRecovery {
            scheduleRetryTimerOnWorkQueue()
        } else {
            cancelRetryTimerOnWorkQueue()
        }

        // P1-R4-01 & P1-R6-02: Preserve last verified deadline if post-reconcile config read transiently fails,
        // and suppress automatic reacquisition when refresh fails.
        let configRefreshFailed: Bool
        let refreshedConfig: HodorConfig
        switch store.loadConfigResult() {
        case .valid(let loaded):
            refreshedConfig = loaded
            lastKnownValidConfig = loaded
            configRefreshFailed = false
        case .missing:
            refreshedConfig = HodorConfig()
            lastKnownValidConfig = refreshedConfig
            configRefreshFailed = false
        case .corrupt(let msg), .ioError(let msg):
            HodorLog.store.error("Post-reconcile config refresh failed (preserving deadline): \(msg, privacy: .public)")
            refreshedConfig = lastKnownValidConfig ?? config
            configRefreshFailed = true
            scheduleRetryTimerOnWorkQueue()
        }

        updateDeadlineTimerOnWorkQueue(for: refreshedConfig)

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

        // P1-R4-09: Reuse verified actual value in status broadcast without an extra synchronous pmset subprocess.
        broadcastStatusOnWorkQueue(knownActual: outcome.verifiedSleepDisabled ?? actual)
        return outcome
    }

    private func updateDeadlineTimerOnWorkQueue(for config: HodorConfig) {
        deadlineTimer?.cancel()
        deadlineTimer = nil

        guard !maintenanceMode, config.enabled, let deadline = config.deadline else { return }
        let interval = deadline.timeIntervalSince(nowProvider())
        if interval <= 0 {
            if retryTimer == nil {
                scheduleRetryTimerOnWorkQueue()
            }
            return
        }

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

    private func encodeCurrentStatusDataOnWorkQueue(knownActual: Bool?) -> Data? {
        let cfg: HodorConfig
        switch store.loadConfigResult() {
        case .valid(let loaded):
            cfg = loaded
        case .missing:
            cfg = HodorConfig()
        case .corrupt, .ioError:
            cfg = lastKnownValidConfig ?? HodorConfig()
        }
        let actual = knownActual ?? pmset.readSleepDisabled()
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
            display: displayProbe(),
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

    private func broadcastStatusOnWorkQueue(knownActual: Bool?) {
        if let data = encodeCurrentStatusDataOnWorkQueue(knownActual: knownActual) {
            xpcServer?.broadcastStatus(data)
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
        HodorLog.daemon.notice("Received \(reason, privacy: .public); restoring and exiting")
        clamshellMonitor?.stop()
        powerMonitor?.stop()
        xpcServer?.stop()
        if let obs = thermalObserver {
            NotificationCenter.default.removeObserver(obs)
            thermalObserver = nil
        }
        if let obs = clockObserver {
            NotificationCenter.default.removeObserver(obs)
            clockObserver = nil
        }

        workQueue.async { [weak self] in
            guard let self else { exit(0) }
            self.deadlineTimer?.cancel()
            self.deadlineTimer = nil
            self.retryTimer?.cancel()
            self.retryTimer = nil
            self.maintenanceLeaseTimer?.cancel()
            self.maintenanceLeaseTimer = nil

            if self.state.ownedByHodor || self.state.pendingRestoreTarget != nil {
                let restoreTarget = self.state.pendingRestoreTarget ?? self.state.originalDisableSleep ?? false
                self.state.pendingRestoreTarget = restoreTarget
                self.state.updatedAt = self.nowProvider()
                var intentPersisted = true
                do {
                    try self.store.saveState(self.state)
                } catch {
                    intentPersisted = false
                    HodorLog.store.error("Failed to persist pendingRestoreTarget on shutdown: \(error.localizedDescription, privacy: .public)")
                }

                if intentPersisted || self.state.durableOwnershipEstablished {
                    do {
                        try self.pmset.setSleepDisabled(restoreTarget)
                        self.state.ownedByHodor = false
                        self.state.durableOwnershipEstablished = false
                        self.state.originalDisableSleep = nil
                        self.state.bootID = nil
                        self.state.pendingRestoreTarget = nil
                        self.state.pendingEmergencySleep = false
                        self.state.lastError = nil
                        self.state.updatedAt = self.nowProvider()
                        do {
                            try self.store.saveState(self.state)
                        } catch {
                            HodorLog.store.error("Restored SleepDisabled=\(restoreTarget ? 1 : 0) on exit, but failed to persist cleared state: \(error.localizedDescription, privacy: .public)")
                        }
                        HodorLog.daemon.notice("Restored SleepDisabled=\(restoreTarget ? 1 : 0) on exit")
                    } catch {
                        self.state.lastError = "Shutdown restore failed: \(error.localizedDescription)"
                        self.state.updatedAt = self.nowProvider()
                        do {
                            try self.store.saveState(self.state)
                        } catch let saveErr {
                            HodorLog.store.error("Failed to persist shutdown restore error state: \(saveErr.localizedDescription, privacy: .public)")
                        }
                        HodorLog.daemon.error("Failed to restore SleepDisabled on exit (pendingRestore preserved): \(error.localizedDescription, privacy: .public)")
                    }
                }
            }

            self.daemonLockLease?.release()
            self.daemonLockLease = nil
            exit(0)
        }
    }
}
