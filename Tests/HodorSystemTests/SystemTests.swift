import Darwin
import Foundation
import Testing
@testable import HodorCore
@testable import HodorSystem

private final class MockDaemonStore: DaemonStateStoring, @unchecked Sendable {
    private let lock = NSLock()
    var stateOnDisk: PersistedState?
    var configOnDisk: HodorConfig?
    var saveStateHook: ((PersistedState) throws -> Void)?
    var saveConfigHook: ((HodorConfig) throws -> Void)?
    var loadConfigHook: (() -> ConfigLoadResult)?
    var invalidStateWrites = 0

    func ensureDirectory() throws {}
    func acquireDaemonLock() throws -> Int32? { nil }
    func savePID(_ pid: pid_t) throws {}

    func loadStateResult() -> StateLoadResult {
        lock.lock()
        defer { lock.unlock() }
        if let s = stateOnDisk { return .valid(s) }
        return .missing
    }

    func loadConfig() -> HodorConfig {
        switch loadConfigResult() {
        case .valid(let c): return c
        case .missing, .corrupt, .ioError: return HodorConfig()
        }
    }

    func loadConfigResult() -> ConfigLoadResult {
        lock.lock()
        let hook = loadConfigHook
        let cfg = configOnDisk
        lock.unlock()
        if let hook { return hook() }
        if let cfg { return .valid(cfg) }
        return .missing
    }

    func saveState(_ state: PersistedState) throws {
        lock.lock()
        if state.validateInvariants() != nil {
            invalidStateWrites += 1
            lock.unlock()
            throw StateStoreError.invalidState(state.validateInvariants()!)
        }
        let hook = saveStateHook
        lock.unlock()
        if let hook {
            try hook(state)
        }
        lock.lock()
        stateOnDisk = state
        lock.unlock()
    }

    func saveConfig(_ config: HodorConfig) throws {
        lock.lock()
        let hook = saveConfigHook
        lock.unlock()
        if let hook {
            try hook(config)
        }
        lock.lock()
        configOnDisk = config
        lock.unlock()
    }
}

private final class MockPmset: PmsetControlling, @unchecked Sendable {
    private let lock = NSLock()
    var actual: Bool? = false
    var readHook: (() -> Bool?)?
    var setHook: ((Bool) throws -> Void)?
    var setCalls: [Bool] = []
    var systemSleepCalls = 0
    var displaySleepCalls = 0
    var readCalls = 0

    func readSleepDisabled() -> Bool? {
        lock.lock()
        readCalls += 1
        let hook = readHook
        let val = actual
        lock.unlock()
        if let hook { return hook() }
        return val
    }

    func setSleepDisabled(_ disabled: Bool) throws {
        lock.lock()
        setCalls.append(disabled)
        let hook = setHook
        lock.unlock()
        if let hook {
            try hook(disabled)
        }
        lock.lock()
        actual = disabled
        lock.unlock()
    }

    func displaySleepNow() throws {
        lock.lock()
        displaySleepCalls += 1
        lock.unlock()
    }

    func systemSleepNow() throws {
        lock.lock()
        systemSleepCalls += 1
        lock.unlock()
    }
}

private func syncCall(_ block: (@escaping @Sendable (Bool, String?) -> Void) -> Void) -> (Bool, String?) {
    let sem = DispatchSemaphore(value: 0)
    final class Box: @unchecked Sendable {
        var result: (Bool, String?) = (false, nil)
    }
    let box = Box()
    block { ok, err in
        box.result = (ok, err)
        sem.signal()
    }
    _ = sem.wait(timeout: .now() + 5.0)
    return box.result
}

@Suite("Hodor System Adapter Tests")
struct SystemTests {
    @Test("P0-05: Strict pmset -g parsing rejects missing, extra-token, or malformed SleepDisabled")
    func testStrictPmsetParsing() {
        let explicitZero = """
        System-wide power settings:
        Currently in use:
         SleepDisabled        0
         sleep                1
        """
        #expect(PmsetClient.parseSleepDisabled(from: explicitZero) == false)

        let explicitOne = """
        System-wide power settings:
        Currently in use:
         SleepDisabled        1
        """
        #expect(PmsetClient.parseSleepDisabled(from: explicitOne) == true)

        let missingField = """
        Currently in use:
         standby              1
         displaysleep         10
        """
        #expect(PmsetClient.parseSleepDisabled(from: missingField) == nil)

        #expect(PmsetClient.parseSleepDisabled(from: "SleepDisabled maybe\n") == nil)
        #expect(PmsetClient.parseSleepDisabled(from: "SleepDisabled 1 invalid\n") == nil)
        #expect(PmsetClient.parseSleepDisabled(from: "SleepDisabled 0\nSleepDisabled 1\n") == nil)
    }

    private static func makeProjectTempDir(prefix: String) -> URL {
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent(".build/test-tmp", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("P0-02, P0-R2-03 & P1-03: StateStore backup recovery and missing-primary rejection")
    func testStateStoreLoadAndBackupRecovery() throws {
        let tmpDir = Self.makeProjectTempDir(prefix: "hodor-test")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = StateStore(directoryPath: tmpDir.path)

        #expect(store.loadStateResult() == .missing)

        let s = PersistedState(ownedByHodor: true, originalDisableSleep: false, bootID: "BOOT-A")
        try store.saveState(s)
        if case .valid(let loaded) = store.loadStateResult() {
            #expect(loaded.ownedByHodor == true)
            #expect(loaded.bootID == "BOOT-A")
        } else {
            Issue.record("Expected valid state")
        }

        try Data("not json".utf8).write(to: store.stateURL)
        if case .valid(let recovered) = store.loadStateResult() {
            #expect(recovered.ownedByHodor == true)
        } else {
            Issue.record("Expected recovery from backup")
        }

        try FileManager.default.removeItem(at: store.stateURL)
        if case .corrupt = store.loadStateResult() {
            // Expected
        } else {
            Issue.record("Expected .corrupt when primary state.json is missing while backup exists")
        }

        try Data("bad primary".utf8).write(to: store.stateURL)
        try Data("still bad".utf8).write(to: store.stateBackupURL)
        if case .corrupt = store.loadStateResult() {
            // Expected
        } else {
            Issue.record("Expected .corrupt when both primary and backup are damaged")
        }
    }

    @Test("P1-09: StateStore exclusive daemon lock prevents duplicate daemon instances and offline races")
    func testDaemonExclusiveLock() throws {
        let tmpDir = Self.makeProjectTempDir(prefix: "hodor-lock")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = StateStore(directoryPath: tmpDir.path)
        #expect(store.isDaemonLockHeld() == false)

        let fd = try store.acquireDaemonLock()
        #expect(fd != nil)
        #expect(store.isDaemonLockHeld() == true)

        let second = try store.acquireDaemonLock()
        #expect(second == nil)

        var caughtBusy = false
        do {
            try store.withExclusiveOfflineLock {}
        } catch StateStoreError.daemonLockBusy {
            caughtBusy = true
        }
        #expect(caughtBusy == true)

        if let fd {
            _ = flock(fd, LOCK_UN)
            _ = close(fd)
        }
        #expect(store.isDaemonLockHeld() == false)

        let result = try store.withExclusiveOfflineLock { 42 }
        #expect(result == 42)
    }

    @Test("P1-R3-11: StateStore rejects non-regular FIFO config file without blocking")
    func testStateStoreRejectsFIFOWithoutBlocking() throws {
        let tmpDir = Self.makeProjectTempDir(prefix: "hodor-fifo")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = StateStore(directoryPath: tmpDir.path)
        try store.ensureDirectory()
        #expect(mkfifo(store.configURL.path, 0o644) == 0)

        let cfg = store.loadConfig()
        #expect(cfg.enabled == false)
    }

    @Test("P1-R3-12: SystemInfo.isAuthorizedAdmin handles high unsigned GIDs (nobody) without trapping")
    func testIsAuthorizedAdminHandlesNobodyUIDSafely() {
        #expect(SystemInfo.isAuthorizedAdmin(uid: 0) == true)
        if let pw = getpwnam("nobody") {
            let nobodyUID = pw.pointee.pw_uid
            #expect(SystemInfo.isAuthorizedAdmin(uid: nobodyUID) == false)
        }
    }
}

@Suite("Hodor Daemon Transaction & Fault-Injection Tests (Round 4 Regressions)")
struct DaemonTransactionTests {
    @Test("P0-R4-01: Failed enable verification + failed rollback restores SleepDisabled=0 without invalid writes")
    func testFailedActivationVerificationAndRollback() {
        let store = MockDaemonStore()
        store.configOnDisk = HodorConfig(enabled: false)
        let pmset = MockPmset()
        pmset.actual = false

        // Simulate setSleepDisabled(true) failing verification AFTER mutating actual to true,
        // AND the subsequent rollback saveConfig(previousConfig) failing once.
        var saveConfigCount = 0
        store.saveConfigHook = { cfg in
            saveConfigCount += 1
            if saveConfigCount == 2 {
                throw StateStoreError.posixFailure(operation: "rename", code: EIO)
            }
            _ = cfg
        }
        pmset.setHook = { disable in
            if disable {
                pmset.actual = true
                throw PmsetError.verificationFailed(expected: true, actual: nil)
            }
        }

        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: true, percent: 90, isValid: true), thermal: .nominal)

        let (ok, _) = syncCall { cb in
            runner.handleSetEnabled(true, durationSeconds: 0, untilUnplug: false, completion: cb)
        }

        #expect(ok == false)
        #expect(store.invalidStateWrites == 0)
        // Compensation MUST have restored SleepDisabled back to false!
        #expect(pmset.actual == false)
        #expect(pmset.setCalls == [true, false])
        #expect(store.configOnDisk?.enabled == false)
        #expect(runner.currentStateForTesting().state.ownedByHodor == false)
    }

    @Test("P0-R4-02: Post-commit config failure on enable never activates SleepDisabled=1")
    func testPostCommitConfigFailureOnEnableCompensates() {
        let store = MockDaemonStore()
        store.configOnDisk = HodorConfig(enabled: false)
        let pmset = MockPmset()
        pmset.actual = false

        var firstSave = true
        store.saveConfigHook = { cfg in
            if firstSave {
                firstSave = false
                // Simulate primary rename succeeded on disk, then parent fsync failed.
                store.configOnDisk = cfg
                throw StateStoreError.postCommitSyncFailure(operation: "fsync(parentDir)", code: EIO)
            }
        }

        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: true, percent: 90, isValid: true), thermal: .nominal)

        let (ok, _) = syncCall { cb in
            runner.handleSetEnabled(true, durationSeconds: 0, untilUnplug: false, completion: cb)
        }

        #expect(ok == false)
        #expect(pmset.actual == false)
        #expect(pmset.setCalls.isEmpty)
        #expect(store.configOnDisk?.enabled == false)
        #expect(runner.currentStateForTesting().state.ownedByHodor == false)
    }

    @Test("P0-R4-03 & P1-R4-06: Persistent storage failure still releases emergency hold once without replaying sleepnow")
    func testPersistentStorageFailureAllowsEmergencyReleaseOnce() {
        let store = MockDaemonStore()
        store.configOnDisk = HodorConfig(enabled: true, sessionBootID: "BOOT-1")
        let pmset = MockPmset()
        pmset.actual = false

        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .closed },
            powerProvider: { PowerSnapshot(onAC: false, percent: 10, isValid: true) },
            thermalProvider: { .nominal }
        )

        // First establish durable ownership on AC power.
        runner.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: true, percent: 80, isValid: true), thermal: .nominal)
        _ = runner.reconcileNowForTesting()
        #expect(pmset.actual == true)
        #expect(runner.currentStateForTesting().state.durableOwnershipEstablished == true)

        // Now storage fails persistently while battery drops to 10% and lid is closed.
        store.saveStateHook = { _ in
            throw StateStoreError.posixFailure(operation: "write(tmp)", code: ENOSPC)
        }
        runner.setTelemetryForTesting(lid: .closed, power: PowerSnapshot(onAC: false, percent: 10, isValid: true), thermal: .nominal)

        // Cycle 1: MUST release SleepDisabled=0 and call systemSleepNow ONCE despite storage failure.
        let out1 = runner.reconcileNowForTesting()
        #expect(pmset.actual == false)
        #expect(pmset.systemSleepCalls == 1)
        #expect(out1.needsRetry == true)

        // Cycle 2: Storage still failing -> MUST NOT replay systemSleepNow a second time!
        _ = runner.reconcileNowForTesting()
        #expect(pmset.systemSleepCalls == 1)
    }

    @Test("P1-R4-01: Transient config read failure preserves active deadline timer and schedules retry")
    func testTransientConfigReadFailurePreservesDeadlineTimer() {
        let store = MockDaemonStore()
        let futureDeadline = Date().addingTimeInterval(3600)
        store.configOnDisk = HodorConfig(enabled: true, deadline: futureDeadline, sessionBootID: "BOOT-1")
        let pmset = MockPmset()
        pmset.actual = false

        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: true, percent: 90, isValid: true), thermal: .nominal)
        _ = runner.reconcileNowForTesting()
        #expect(runner.currentStateForTesting().hasDeadlineTimer == true)

        // Inject transient I/O error on config read.
        store.loadConfigHook = { .ioError("Transient EIO") }
        _ = runner.reconcileNowForTesting()

        let snap = runner.currentStateForTesting()
        #expect(snap.hasDeadlineTimer == true)
        #expect(snap.hasRetryTimer == true)
    }

    @Test("P1-R4-02: Pending emergency restoration crossing expiration or unplug suppresses sleepnow and resets config")
    func testPendingEmergencyCrossingExpirationAndUnplug() {
        let now = Date()
        let expiredCfg = HodorConfig(
            enabled: true,
            deadline: now.addingTimeInterval(-5),
            sessionBootID: "BOOT-1"
        )
        let pendingState = PersistedState(
            ownedByHodor: true,
            originalDisableSleep: false,
            lowBatteryLatched: true,
            bootID: "BOOT-1",
            pendingRestoreTarget: false,
            pendingConfigReset: false,
            pendingEmergencySleep: true
        )
        let resExpired = Reconciler.reconcile(
            state: pendingState,
            inputs: ReconcileInputs(
                config: expiredCfg,
                lid: .closed,
                lidChanged: false,
                power: PowerSnapshot(onAC: false, percent: 10, isValid: true),
                display: .noExternal,
                thermal: .nominal,
                sleepDisabledActual: true,
                currentBootID: "BOOT-1"
            ),
            now: now
        )
        #expect(resExpired.actions.contains(.resetConfigToDisabled))
        #expect(!resExpired.actions.contains(.systemSleepNow))

        let unplugCfg = HodorConfig(
            enabled: true,
            untilUnplug: true,
            sessionBootID: "BOOT-1"
        )
        let resUnplug = Reconciler.reconcile(
            state: pendingState,
            inputs: ReconcileInputs(
                config: unplugCfg,
                lid: .closed,
                lidChanged: false,
                power: PowerSnapshot(onAC: false, percent: 10, isValid: true),
                display: .noExternal,
                thermal: .nominal,
                sleepDisabledActual: true,
                currentBootID: "BOOT-1"
            ),
            now: now
        )
        #expect(resUnplug.actions.contains(.resetConfigToDisabled))
        #expect(!resUnplug.actions.contains(.systemSleepNow))
    }

    @Test("P1-R4-03: Safety recovery during pending restoration re-acquires active hold immediately")
    func testSafetyRecoveryReacquiresHold() {
        let store = MockDaemonStore()
        store.configOnDisk = HodorConfig(enabled: true, sessionBootID: "BOOT-1")
        store.stateOnDisk = PersistedState(
            ownedByHodor: true,
            originalDisableSleep: false,
            lowBatteryLatched: true,
            bootID: "BOOT-1",
            pendingRestoreTarget: false,
            pendingEmergencySleep: true
        )
        let pmset = MockPmset()
        pmset.actual = true

        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .closed },
            powerProvider: { PowerSnapshot(onAC: true, percent: 25, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner.loadInitialStateOnWorkQueue()
        runner.setTelemetryForTesting(lid: .closed, power: PowerSnapshot(onAC: true, percent: 25, isValid: true), thermal: .nominal)

        _ = runner.reconcileNowForTesting()

        // Pending restore completed AND follow-up reconcile immediately re-acquired the hold!
        #expect(pmset.systemSleepCalls == 0)
        #expect(pmset.actual == true)
        #expect(runner.currentStateForTesting().state.ownedByHodor == true)
    }

    @Test("P1-R4-04: Degraded startup recovery retains failed config reset so restart does not reactivate hold")
    func testDegradedStartupRecoveryPreservesFailedConfigReset() {
        let store = MockDaemonStore()
        store.configOnDisk = HodorConfig(enabled: true, sessionBootID: "BOOT-1")
        store.stateOnDisk = PersistedState(
            ownedByHodor: true,
            originalDisableSleep: false,
            bootID: "BOOT-1"
        )
        let pmset = MockPmset()
        pmset.actual = true

        store.saveConfigHook = { _ in
            throw StateStoreError.posixFailure(operation: "rename", code: EIO)
        }

        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner.loadInitialStateOnWorkQueue()
        runner.recoverManagedHoldBeforeStartupExit()

        #expect(pmset.actual == false)
        // Config reset failed -> pendingConfigReset MUST remain persisted on disk!
        #expect(store.stateOnDisk?.pendingConfigReset == true)

        // Simulate daemon restart after config storage recovers: MUST reset config and NOT re-enable SleepDisabled=1!
        store.saveConfigHook = nil
        let restarted = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        restarted.loadInitialStateOnWorkQueue()
        restarted.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: true, percent: 90, isValid: true), thermal: .nominal)
        _ = restarted.reconcileNowForTesting()

        #expect(store.configOnDisk?.enabled == false)
        #expect(pmset.actual == false)
        #expect(!pmset.setCalls.contains(true))
        #expect(pmset.setCalls == [false, false])
    }

    @Test("v1.0.5 P0-04: Degraded startup recovery on a new boot releases SleepDisabled=0 despite sustained saveState ENOSPC")
    func testDegradedStartupRebootRecoveryUnderSustainedStorageFailure() {
        let store = MockDaemonStore()
        store.configOnDisk = HodorConfig(enabled: true, sessionBootID: "BOOT-OLD")
        store.stateOnDisk = PersistedState(
            ownedByHodor: true,
            originalDisableSleep: false,
            bootID: "BOOT-OLD"
        )
        let pmset = MockPmset()
        pmset.actual = true

        // Sustained pre-commit storage failure (ENOSPC) during degraded startup on a new boot.
        store.saveStateHook = { _ in
            throw StateStoreError.posixFailure(operation: "write(tmp)", code: ENOSPC)
        }

        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-NEW" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner.loadInitialStateOnWorkQueue()
        runner.recoverManagedHoldBeforeStartupExit()

        // Must NOT leave SleepDisabled=1 behind before exiting!
        #expect(pmset.actual == false)
        #expect(pmset.setCalls == [false])
        #expect(store.configOnDisk?.enabled == false)
    }

    @Test("v1.0.5 P0-04: Same-boot degraded startup with persisted thermalLatched samples live thermal state and releases SleepDisabled=0 despite ENOSPC")
    func testDegradedStartupSameBootThermalLatchUnderSustainedStorageFailure() {
        let store = MockDaemonStore()
        store.configOnDisk = HodorConfig(enabled: true, sessionBootID: "BOOT-1")
        store.stateOnDisk = PersistedState(
            ownedByHodor: true,
            originalDisableSleep: false,
            lowBatteryLatched: false,
            thermalLatched: true,
            bootID: "BOOT-1",
            pendingRestoreTarget: false
        )
        let pmset = MockPmset()
        pmset.actual = true

        store.saveStateHook = { _ in
            throw StateStoreError.posixFailure(operation: "write(tmp)", code: ENOSPC)
        }

        // Real thermal state is still .critical on the same boot while ClamshellMonitor/PowerSourceMonitor failed to start.
        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .critical }
        )
        runner.loadInitialStateOnWorkQueue()
        runner.recoverManagedHoldBeforeStartupExit()

        #expect(pmset.actual == false)
        #expect(pmset.setCalls == [false])
        #expect(store.configOnDisk?.enabled == false)
    }

    @Test("v1.0.5 P0-04: Same-boot degraded startup with missing/corrupt/ioError config preserves thermalLatched and releases SleepDisabled=0 despite ENOSPC")
    func testDegradedStartupSameBootThermalLatchWithUnavailableConfigUnderENOSPC() {
        let unavailableConfigs: [ConfigLoadResult] = [
            .missing,
            .corrupt("Corrupted config.json"),
            .ioError("EIO reading config.json"),
        ]

        for configResult in unavailableConfigs {
            let store = MockDaemonStore()
            store.configOnDisk = nil
            store.loadConfigHook = { configResult }
            store.stateOnDisk = PersistedState(
                ownedByHodor: true,
                originalDisableSleep: false,
                lowBatteryLatched: false,
                thermalLatched: true,
                bootID: "BOOT-1",
                pendingRestoreTarget: false
            )
            let pmset = MockPmset()
            pmset.actual = true

            store.saveStateHook = { _ in
                throw StateStoreError.posixFailure(operation: "write(tmp)", code: ENOSPC)
            }

            let runner = DaemonRunner(
                store: store,
                pmset: pmset,
                bootIDProvider: { "BOOT-1" },
                displayProbe: { .noExternal },
                lidProvider: { .open },
                powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
                thermalProvider: { .critical }
            )
            runner.loadInitialStateOnWorkQueue()
            runner.recoverManagedHoldBeforeStartupExit()

            #expect(pmset.actual == false)
            #expect(pmset.setCalls == [false])
            #expect(store.configOnDisk?.enabled == false)
        }
    }

    @Test("v1.0.5 P0-04: Same-boot degraded startup with missing/corrupt/ioError config preserves lowBatteryLatched above default 20% and releases SleepDisabled=0 despite ENOSPC")
    func testDegradedStartupSameBootLowBatteryLatchWithUnavailableConfigUnderENOSPC() {
        let unavailableConfigs: [ConfigLoadResult] = [
            .missing,
            .corrupt("Corrupted config.json"),
            .ioError("EIO reading config.json"),
        ]

        for configResult in unavailableConfigs {
            let store = MockDaemonStore()
            store.configOnDisk = nil
            store.loadConfigHook = { configResult }
            store.stateOnDisk = PersistedState(
                ownedByHodor: true,
                originalDisableSleep: false,
                lowBatteryLatched: true,
                thermalLatched: false,
                bootID: "BOOT-1",
                pendingRestoreTarget: false
            )
            let pmset = MockPmset()
            pmset.actual = true

            store.saveStateHook = { _ in
                throw StateStoreError.posixFailure(operation: "write(tmp)", code: ENOSPC)
            }

            // Battery is 25% on battery (above fallback default 20% recovery, but user's custom threshold is unknown).
            let runner = DaemonRunner(
                store: store,
                pmset: pmset,
                bootIDProvider: { "BOOT-1" },
                displayProbe: { .noExternal },
                lidProvider: { .open },
                powerProvider: { PowerSnapshot(onAC: false, percent: 25, isValid: true) },
                thermalProvider: { .nominal }
            )
            runner.loadInitialStateOnWorkQueue()
            runner.recoverManagedHoldBeforeStartupExit()

            #expect(pmset.actual == false)
            #expect(pmset.setCalls == [false])
            #expect(store.configOnDisk?.enabled == false)
        }
    }

    @Test("v1.0.5 P0-04: Normal reconcile with missing config preserves lowBatteryLatched above default 20% and releases SleepDisabled=0 despite ENOSPC")
    func testNormalReconcileSameBootLowBatteryLatchWithMissingConfigUnderENOSPC() {
        let store = MockDaemonStore()
        store.configOnDisk = nil
        store.loadConfigHook = { .missing }
        store.stateOnDisk = PersistedState(
            ownedByHodor: true,
            originalDisableSleep: false,
            lowBatteryLatched: true,
            thermalLatched: false,
            bootID: "BOOT-1",
            pendingRestoreTarget: nil
        )
        let pmset = MockPmset()
        pmset.actual = true

        store.saveStateHook = { _ in
            throw StateStoreError.posixFailure(operation: "write(tmp)", code: ENOSPC)
        }

        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: false, percent: 25, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner.loadInitialStateOnWorkQueue()
        runner.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: false, percent: 25, isValid: true), thermal: .nominal)
        _ = runner.reconcileNowForTesting()

        #expect(pmset.actual == false)
        #expect(pmset.setCalls == [false])
    }

    @Test("v1.0.5 P0-R9-01: Cached custom threshold + missing config under sustained ENOSPC preserves lowBatteryLatched and releases SleepDisabled=0")
    func testNormalReconcileCachedCustomThresholdThenMissingConfigUnderENOSPC() {
        let store = MockDaemonStore()
        // Step 1: Load a valid custom config with recoveryBatteryThreshold = 40%.
        store.configOnDisk = HodorConfig(
            enabled: true,
            lowBatteryThreshold: 30,
            recoveryBatteryThreshold: 40,
            sessionBootID: "BOOT-1"
        )
        store.stateOnDisk = PersistedState(
            ownedByHodor: true,
            originalDisableSleep: false,
            lowBatteryLatched: true,
            thermalLatched: false,
            bootID: "BOOT-1",
            pendingRestoreTarget: nil
        )
        let pmset = MockPmset()
        pmset.actual = true

        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: false, percent: 25, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner.loadInitialStateOnWorkQueue()

        // Step 2: config.json disappears while storage fails persistently with ENOSPC and battery is 25% (< 40% custom recovery, > 20% default).
        store.configOnDisk = nil
        store.loadConfigHook = { .missing }
        store.saveStateHook = { _ in
            throw StateStoreError.posixFailure(operation: "write(tmp)", code: ENOSPC)
        }
        runner.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: false, percent: 25, isValid: true), thermal: .nominal)
        _ = runner.reconcileNowForTesting()

        #expect(runner.currentStateForTesting().state.lowBatteryLatched == true)
        #expect(pmset.actual == false)
        #expect(pmset.setCalls == [false])
    }

    @Test("v1.0.5 P1-R9-01: Missing config followed by corrupt/ioError does not resurrect previously enabled session")
    func testMissingThenCorruptConfigDoesNotResurrectPreviouslyEnabledSession() {
        let store = MockDaemonStore()
        store.configOnDisk = HodorConfig(
            enabled: true,
            lowBatteryThreshold: 25,
            recoveryBatteryThreshold: 35,
            deadline: Date().addingTimeInterval(3600),
            untilUnplug: true,
            sessionBootID: "BOOT-1"
        )
        let pmset = MockPmset()
        pmset.actual = false

        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner.loadInitialStateOnWorkQueue()
        runner.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: true, percent: 90, isValid: true), thermal: .nominal)

        // Step 1: Active session acquires SleepDisabled=1 and caches enabled config.
        _ = runner.reconcileNowForTesting()
        #expect(pmset.actual == true)
        #expect(runner.currentStateForTesting().state.ownedByHodor == true)

        // Step 2: config.json is confirmed missing -> releases SleepDisabled=0 and invalidates cached session enablement.
        store.configOnDisk = nil
        store.loadConfigHook = { .missing }
        _ = runner.reconcileNowForTesting()
        #expect(pmset.actual == false)
        #expect(runner.currentStateForTesting().state.ownedByHodor == false)

        // Step 3: Subsequent .corrupt or .ioError MUST NOT resurrect the previously enabled session!
        store.loadConfigHook = { .corrupt("Simulated corrupt config") }
        _ = runner.reconcileNowForTesting()
        #expect(pmset.actual == false)
        #expect(runner.currentStateForTesting().state.ownedByHodor == false)

        store.loadConfigHook = { .ioError("Simulated EIO") }
        _ = runner.reconcileNowForTesting()
        #expect(pmset.actual == false)
        #expect(runner.currentStateForTesting().state.ownedByHodor == false)
    }

    @Test("v1.0.5 P1-R10-01: Pending config reset preserves cached custom thresholds and never pollutes an empty cache")
    func testPendingConfigResetPreservesCustomThresholdsAndAvoidsEmptyCachePollution() {
        // Case 1: Cached custom 40% recovery threshold + pendingConfigReset + .missing -> preserves 40% threshold and keeps latch at 25%.
        let store1 = MockDaemonStore()
        store1.configOnDisk = HodorConfig(
            enabled: true,
            lowBatteryThreshold: 30,
            recoveryBatteryThreshold: 40,
            sessionBootID: "BOOT-1"
        )
        store1.stateOnDisk = PersistedState(
            lowBatteryLatched: true,
            pendingConfigReset: true
        )
        let pmset1 = MockPmset()
        pmset1.actual = false

        let runner1 = DaemonRunner(
            store: store1,
            pmset: pmset1,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: false, percent: 25, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner1.loadInitialStateOnWorkQueue()
        store1.configOnDisk = nil
        store1.loadConfigHook = { .missing }
        runner1.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: false, percent: 25, isValid: true), thermal: .nominal)

        _ = runner1.reconcileNowForTesting()
        #expect(store1.configOnDisk?.enabled == false)
        #expect(store1.configOnDisk?.recoveryBatteryThreshold == 40)
        #expect(runner1.currentStateForTesting().state.lowBatteryLatched == true)

        // Case 2: No cache + pendingConfigReset + repeated .missing -> empty cache stays unpolluted and second reconcile keeps latch at 25%.
        let store2 = MockDaemonStore()
        store2.configOnDisk = nil
        store2.loadConfigHook = { .missing }
        store2.stateOnDisk = PersistedState(
            lowBatteryLatched: true,
            pendingConfigReset: true
        )
        let pmset2 = MockPmset()
        pmset2.actual = false

        let runner2 = DaemonRunner(
            store: store2,
            pmset: pmset2,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: false, percent: 25, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner2.loadInitialStateOnWorkQueue()
        runner2.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: false, percent: 25, isValid: true), thermal: .nominal)

        _ = runner2.reconcileNowForTesting()
        #expect(runner2.currentStateForTesting().state.lowBatteryLatched == true)
        _ = runner2.reconcileNowForTesting()
        #expect(runner2.currentStateForTesting().state.lowBatteryLatched == true)
    }

    @Test("v1.0.5 P1-R10-02: Failed handleSetEnabled(false) on .missing followed by .ioError does not resurrect previously enabled session")
    func testFailedDisableOnMissingFollowedByIOErrorDoesNotResurrectSession() {
        let store = MockDaemonStore()
        store.configOnDisk = HodorConfig(
            enabled: true,
            lowBatteryThreshold: 25,
            recoveryBatteryThreshold: 35,
            sessionBootID: "BOOT-1"
        )
        let pmset = MockPmset()
        pmset.actual = false

        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner.loadInitialStateOnWorkQueue()
        runner.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: true, percent: 90, isValid: true), thermal: .nominal)

        // Step 1: Active session caches enabled config.
        _ = runner.reconcileNowForTesting()
        #expect(pmset.actual == true)

        // Step 2: Release hold cleanly via .missing first (or simulate unowned state), then disable hits .missing + ENOSPC.
        store.configOnDisk = nil
        store.loadConfigHook = { .missing }
        store.saveConfigHook = { _ in
            throw StateStoreError.posixFailure(operation: "write(tmp)", code: ENOSPC)
        }
        let (disableOK, _) = syncCall { cb in
            runner.handleSetEnabled(false, durationSeconds: 0, untilUnplug: false, completion: cb)
        }
        #expect(disableOK == false)

        // Step 3: Subsequent .ioError MUST NOT resurrect the previously enabled session!
        store.saveConfigHook = nil
        store.loadConfigHook = { .ioError("Simulated EIO") }
        _ = runner.reconcileNowForTesting()
        #expect(pmset.actual == false)
        #expect(runner.currentStateForTesting().state.ownedByHodor == false)
    }

    @Test("v1.0.5 P1-R11-01: Failed handleSetEnabled(false) on .missing clears pending enabled rollback so subsequent reconcile cannot resurrect session")
    func testFailedDisableOnMissingClearsPendingEnabledRollback() {
        let store = MockDaemonStore()
        let origCfg = HodorConfig(
            enabled: true,
            lowBatteryThreshold: 25,
            recoveryBatteryThreshold: 35,
            deadline: Date().addingTimeInterval(1800),
            untilUnplug: false,
            sessionBootID: "BOOT-1"
        )
        store.configOnDisk = origCfg
        store.stateOnDisk = PersistedState(ownedByHodor: true, originalDisableSleep: false, bootID: "BOOT-1")
        let pmset = MockPmset()
        pmset.actual = true

        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner.loadInitialStateOnWorkQueue()
        runner.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: true, percent: 90, isValid: true), thermal: .nominal)

        // Step 1: Active session update fails post-commit AND rollback saveConfig fails -> leaves pendingRollbackConfig(enabled: true).
        var saveAttempt = 0
        store.saveConfigHook = { cfg in
            saveAttempt += 1
            if saveAttempt == 1 {
                store.configOnDisk = cfg
                throw StateStoreError.postCommitSyncFailure(operation: "fsync(parentDir)", code: EIO)
            }
            throw StateStoreError.posixFailure(operation: "write(tmp)", code: ENOSPC)
        }
        let (enOK, _) = syncCall { cb in
            runner.handleSetEnabled(true, durationSeconds: 0, untilUnplug: true, completion: cb)
        }
        #expect(enOK == false)

        // Step 2: Disable observes .missing and saveConfig fails with ENOSPC.
        store.configOnDisk = nil
        store.loadConfigHook = { .missing }
        let (disOK, _) = syncCall { cb in
            runner.handleSetEnabled(false, durationSeconds: 0, untilUnplug: false, completion: cb)
        }
        #expect(disOK == false)

        // Step 3: Writes recover while reads return .ioError -> MUST release hold and NOT resurrect enabled=true!
        store.saveConfigHook = nil
        store.loadConfigHook = { .ioError("Simulated EIO") }
        _ = runner.reconcileNowForTesting()
        #expect(pmset.actual == false)
        #expect(runner.currentStateForTesting().state.ownedByHodor == false)
        #expect(store.configOnDisk?.enabled != true)
    }

    @Test("v1.0.5 P1-R12-01: Status read observing .missing invalidates cached enabled session so subsequent .ioError reconcile cannot resurrect SleepDisabled=1")
    func testStatusReadOnMissingInvalidatesEnabledCacheBeforeIOError() throws {
        let store = MockDaemonStore()
        store.configOnDisk = HodorConfig(
            enabled: true,
            lowBatteryThreshold: 25,
            recoveryBatteryThreshold: 35,
            sessionBootID: "BOOT-1"
        )
        let pmset = MockPmset()
        pmset.actual = false

        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner.loadInitialStateOnWorkQueue()
        runner.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: true, percent: 90, isValid: true), thermal: .nominal)

        // Step 1: Active session acquires SleepDisabled=1 and caches enabled config.
        _ = runner.reconcileNowForTesting()
        #expect(pmset.actual == true)
        #expect(runner.currentStateForTesting().state.ownedByHodor == true)

        // Step 2: config.json disappears and a status read observes .missing.
        store.configOnDisk = nil
        store.loadConfigHook = { .missing }
        let sem = DispatchSemaphore(value: 0)
        final class DataBox: @unchecked Sendable { var data: Data? }
        let dataBox = DataBox()
        runner.handleGetStatusData { d in dataBox.data = d; sem.signal() }
        _ = sem.wait(timeout: .now() + 2.0)
        let snap = try HodorJSONCoding.makeDecoder().decode(HodorStatusSnapshot.self, from: #require(dataBox.data))
        #expect(snap.desiredEnabled == false)
        #expect(snap.lowBatteryThreshold == 25)
        #expect(snap.recoveryBatteryThreshold == 35)

        // Step 3: Subsequent .ioError reconcile MUST release SleepDisabled=0 and NOT resurrect enabled=true!
        store.loadConfigHook = { .ioError("Simulated EIO") }
        _ = runner.reconcileNowForTesting()
        #expect(pmset.actual == false)
        #expect(runner.currentStateForTesting().state.ownedByHodor == false)
    }

    @Test("v1.0.5 P1-R13-01: Failed enable whose reconcile observed .missing does not resurrect enabled previousConfig")
    func testFailedEnableAfterMissingDoesNotResurrectPreviousEnabledSession() {
        let store = MockDaemonStore()
        store.configOnDisk = HodorConfig(
            enabled: true,
            lowBatteryThreshold: 25,
            recoveryBatteryThreshold: 35,
            sessionBootID: "BOOT-1"
        )
        let pmset = MockPmset()
        pmset.actual = false

        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner.loadInitialStateOnWorkQueue()
        runner.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: true, percent: 90, isValid: true), thermal: .nominal)

        // Step 1: Active session acquires SleepDisabled=1.
        _ = runner.reconcileNowForTesting()
        #expect(pmset.actual == true)

        // Step 2: Update enable preset; simulate config.json disappearing right after saveConfig so reconcile observes .missing.
        var removedAfterSave = false
        store.saveConfigHook = { cfg in
            if !removedAfterSave {
                removedAfterSave = true
                store.configOnDisk = nil
                store.loadConfigHook = { .missing }
            }
            _ = cfg
        }
        let (ok, _) = syncCall { cb in
            runner.handleSetEnabled(true, durationSeconds: 1800, untilUnplug: false, completion: cb)
        }
        #expect(ok == false)
        // Compensation MUST NOT resurrect SleepDisabled=1 or write enabled=true back!
        #expect(pmset.actual == false)
        #expect(runner.currentStateForTesting().state.ownedByHodor == false)
        #expect(store.configOnDisk?.enabled != true)
    }

    @Test("P1-R4-05: Post-commit state failure synchronizes memory with primary disk and schedules retry")
    func testPostCommitStateFailureSynchronizesMemory() {
        let store = MockDaemonStore()
        store.configOnDisk = HodorConfig(enabled: true, sessionBootID: "BOOT-1")
        let pmset = MockPmset()
        pmset.actual = false

        store.saveStateHook = { state in
            // Primary write succeeds on disk, then backup write fails post-commit.
            store.stateOnDisk = state
            throw StateStoreError.postCommitSyncFailure(operation: "backup(rename)", code: EIO)
        }

        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: true, percent: 90, isValid: true), thermal: .nominal)

        let out = runner.reconcileNowForTesting()
        let snap = runner.currentStateForTesting()
        #expect(out.succeeded == false)
        #expect(out.needsRetry == true)
        #expect(snap.hasRetryTimer == true)
        // In-memory ownership MUST match primary disk ownership!
        #expect(snap.state.ownedByHodor == store.stateOnDisk?.ownedByHodor)
    }

    @Test("P1-R4-07: Manual restore preserves battery and thermal hysteresis latches")
    func testManualRestorePreservesHysteresis() {
        let store = MockDaemonStore()
        store.configOnDisk = HodorConfig(enabled: true, lowBatteryThreshold: 15, recoveryBatteryThreshold: 20, sessionBootID: "BOOT-1")
        store.stateOnDisk = PersistedState(
            lowBatteryLatched: true,
            thermalLatched: true
        )
        let pmset = MockPmset()
        pmset.actual = false

        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: false, percent: 16, isValid: true) },
            thermalProvider: { .fair }
        )
        runner.loadInitialStateOnWorkQueue()
        runner.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: false, percent: 16, isValid: true), thermal: .fair)

        let (restoreOK, _) = syncCall { cb in
            runner.handleRestoreAndReset(completion: cb)
        }
        #expect(restoreOK == true)

        // At 16% battery (below 20% recovery) and .fair thermal (not .nominal), latches MUST remain active.
        let snap = runner.currentStateForTesting().state
        #expect(snap.lowBatteryLatched == true)
        #expect(snap.thermalLatched == true)

        let (enableOK, _) = syncCall { cb in
            runner.handleSetEnabled(true, durationSeconds: 0, untilUnplug: false, completion: cb)
        }
        #expect(enableOK == false)
    }

    @Test("P1-R4-08: Repeated uninstall preparation rejects unavailable or inconsistent current readback")
    func testRepeatedUninstallPreparationRejectsStaleEvidence() {
        let store = MockDaemonStore()
        store.configOnDisk = HodorConfig(enabled: false)
        store.stateOnDisk = PersistedState(uninstallVerifiedTarget: false)
        let pmset = MockPmset()

        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner.loadInitialStateOnWorkQueue()

        // Case 1: Current readback unavailable -> MUST fail despite prior uninstallVerifiedTarget=false.
        pmset.actual = nil
        let (okUnavailable, _) = syncCall { cb in
            runner.handlePrepareUninstall(completion: cb)
        }
        #expect(okUnavailable == false)

        // Case 2: Current unowned readback is true (inconsistent with prior false) -> MUST fail.
        pmset.actual = true
        let (okInconsistent, _) = syncCall { cb in
            runner.handlePrepareUninstall(completion: cb)
        }
        #expect(okInconsistent == false)
    }

    @Test("P1-R4-09: Enable transaction reuses verified readback without redundant pmset reads")
    func testEnableReusesVerifiedReadbackForLatencyBudget() {
        let store = MockDaemonStore()
        store.configOnDisk = HodorConfig(enabled: false)
        let pmset = MockPmset()
        pmset.actual = false

        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: true, percent: 90, isValid: true), thermal: .nominal)

        let (ok, _) = syncCall { cb in
            runner.handleSetEnabled(true, durationSeconds: 0, untilUnplug: false, completion: cb)
        }
        #expect(ok == true)
        // Exactly 1 initial readSleepDisabled + 1 setSleepDisabled(true); NO redundant status or post-enable reads!
        #expect(pmset.readCalls == 1)
        #expect(pmset.setCalls == [true])
    }

    @Test("P1-R4-10 & P2-R4-01: Missing boot ID completes config-only recovery and orphaned manualRecoveryInProgress is rejected")
    func testMissingBootIDConfigOnlyRecoveryAndManualRecoveryInvariant() {
        let orphan = PersistedState(manualRecoveryInProgress: true)
        #expect(orphan.validateInvariants() != nil)

        let pendingReset = PersistedState(
            pendingConfigReset: true,
            recoveryRequired: true,
            manualRecoveryInProgress: true
        )
        #expect(pendingReset.validateInvariants() == nil)

        let res = Reconciler.reconcile(
            state: pendingReset,
            inputs: ReconcileInputs(
                config: HodorConfig(enabled: true),
                lid: .open,
                lidChanged: false,
                power: PowerSnapshot(onAC: true, percent: 90, isValid: true),
                display: .noExternal,
                thermal: .nominal,
                sleepDisabledActual: false,
                currentBootID: nil
            )
        )
        #expect(res.actions.contains(.resetConfigToDisabled))
        #expect(res.nextState.pendingConfigReset == false)
        #expect(res.nextState.recoveryRequired == false)
        #expect(res.nextState.manualRecoveryInProgress == false)
    }

    @Test("P1-R4-11: Stale emergency sleep eligibility revalidated right before execution suppresses sleepnow")
    func testExecutionTimeEmergencySleepRevalidation() {
        let store = MockDaemonStore()
        store.configOnDisk = HodorConfig(enabled: true, sessionBootID: "BOOT-1")
        let pmset = MockPmset()
        pmset.actual = true

        // Simulate lid opening AFTER reconcile planned .systemSleepNow (during pmset restore).
        final class LidBox: @unchecked Sendable {
            var value: LidState = .closed
        }
        let liveLid = LidBox()
        pmset.setHook = { _ in
            liveLid.value = .open
        }

        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { liveLid.value },
            powerProvider: { PowerSnapshot(onAC: false, percent: 10, isValid: true) },
            thermalProvider: { .nominal }
        )
        store.stateOnDisk = PersistedState(ownedByHodor: true, originalDisableSleep: false, bootID: "BOOT-1")
        runner.loadInitialStateOnWorkQueue()
        runner.setTelemetryForTesting(lid: .closed, power: PowerSnapshot(onAC: false, percent: 10, isValid: true), thermal: .nominal)

        _ = runner.reconcileNowForTesting()
        #expect(pmset.actual == false)
        #expect(pmset.systemSleepCalls == 0)
    }

    @Test("P0-R5-01: Persistent postCommitSyncFailure during emergency safety release does not deadlock")
    func testPersistentPostCommitFailureAllowsEmergencyRelease() {
        let store = MockDaemonStore()
        store.configOnDisk = HodorConfig(enabled: true, sessionBootID: "BOOT-1")
        let pmset = MockPmset()
        pmset.actual = false

        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .closed },
            powerProvider: { PowerSnapshot(onAC: false, percent: 10, isValid: true) },
            thermalProvider: { .nominal }
        )

        // Establish durable ownership on AC power first.
        runner.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: true, percent: 80, isValid: true), thermal: .nominal)
        _ = runner.reconcileNowForTesting()
        #expect(pmset.actual == true)
        #expect(runner.currentStateForTesting().state.durableOwnershipEstablished == true)

        // Inject persistent post-commit sync failure (primary state.json succeeds, backup/fsync fails).
        store.saveStateHook = { state in
            store.stateOnDisk = state
            throw StateStoreError.postCommitSyncFailure(operation: "fsync(parentDir)", code: EIO)
        }
        runner.setTelemetryForTesting(lid: .closed, power: PowerSnapshot(onAC: false, percent: 10, isValid: true), thermal: .nominal)

        // Cycle 1: MUST release SleepDisabled=0 and invoke systemSleepNow once without deadlocking.
        let out1 = runner.reconcileNowForTesting()
        #expect(pmset.actual == false)
        #expect(pmset.systemSleepCalls == 1)
        #expect(out1.finalState.pendingIntentUncommitted == false)
        #expect(out1.needsRetry == true)

        // Cycle 2: Must NOT replay systemSleepNow on retry.
        _ = runner.reconcileNowForTesting()
        #expect(pmset.systemSleepCalls == 1)
    }

    @Test("P1-R5-01 & P2-R6-01: Persistent postCommitSyncFailure during initial non-emergency intent persist still completes restore and reset")
    func testPersistentPostCommitFailureAllowsNonEmergencyRestoreAndReset() {
        let store = MockDaemonStore()
        store.configOnDisk = HodorConfig(
            enabled: true,
            deadline: Date().addingTimeInterval(-60),
            sessionBootID: "BOOT-1"
        )
        store.stateOnDisk = PersistedState(
            ownedByHodor: true,
            originalDisableSleep: false,
            bootID: "BOOT-1",
            pendingRestoreTarget: false,
            pendingConfigReset: false
        )
        let pmset = MockPmset()
        pmset.actual = true

        var events: [String] = []
        store.saveStateHook = { state in
            events.append("saveState(pendingReset=\(state.pendingConfigReset))")
            store.stateOnDisk = state
            throw StateStoreError.postCommitSyncFailure(operation: "backup(rename)", code: EIO)
        }
        pmset.setHook = { disable in
            events.append("setSleepDisabled(\(disable))")
        }
        store.saveConfigHook = { cfg in
            events.append("saveConfig(enabled=\(cfg.enabled))")
        }

        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner.loadInitialStateOnWorkQueue()
        runner.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: true, percent: 90, isValid: true), thermal: .nominal)

        let out = runner.reconcileNowForTesting()
        #expect(Array(events.prefix(3)) == [
            "saveState(pendingReset=true)",
            "setSleepDisabled(false)",
            "saveConfig(enabled=false)",
        ])
        #expect(pmset.actual == false)
        #expect(store.configOnDisk?.enabled == false)
        #expect(out.finalState.pendingIntentUncommitted == false)
        #expect(out.finalState.ownedByHodor == false)
        #expect(out.finalState.pendingRestoreTarget == nil)
        #expect(out.finalState.pendingConfigReset == false)
        #expect(out.configResetCommitted == true)
        #expect(out.needsRetry == true)
    }

    // MARK: - v1.0.5 Daemon & XPCServer Regression Tests

    @Test("v1.0.5 P0-05: Graceful shutdown handles durable pending restore PostCommitError and preserves recoveryRequired lastError")
    func testGracefulShutdownCleanupSafety() {
        // Case 1: Owned hold with PostCommitError during shutdown still restores SleepDisabled=0.
        let store1 = MockDaemonStore()
        store1.configOnDisk = HodorConfig(enabled: true, sessionBootID: "BOOT-1")
        store1.stateOnDisk = PersistedState(ownedByHodor: true, originalDisableSleep: false, bootID: "BOOT-1")
        store1.saveStateHook = { state in
            store1.stateOnDisk = state
            throw StateStoreError.postCommitSyncFailure(operation: "backup(rename)", code: EIO)
        }
        let pmset1 = MockPmset()
        pmset1.actual = true

        let runner1 = DaemonRunner(
            store: store1,
            pmset: pmset1,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner1.loadInitialStateOnWorkQueue()
        runner1.performGracefulShutdownCleanupForTesting()
        #expect(pmset1.actual == false)
        #expect(runner1.currentStateForTesting().state.pendingIntentUncommitted == false)

        // Case 2: recoveryRequired preserves diagnostic lastError after shutdown cleanup.
        let store2 = MockDaemonStore()
        store2.configOnDisk = HodorConfig(enabled: false)
        store2.stateOnDisk = PersistedState(
            pendingRestoreTarget: false,
            recoveryRequired: true,
            lastError: "Corrupt state.json detected at startup"
        )
        let pmset2 = MockPmset()
        pmset2.actual = true
        let runner2 = DaemonRunner(
            store: store2,
            pmset: pmset2,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner2.loadInitialStateOnWorkQueue()
        runner2.performGracefulShutdownCleanupForTesting()
        #expect(pmset2.actual == false)
        #expect(runner2.currentStateForTesting().state.lastError == "Corrupt state.json detected at startup")
    }

    @Test("v1.0.5 P1-01: Threshold PostCommitError syncs in-memory cache and active-session rollback preserves retry")
    func testThresholdPostCommitSyncAndRollback() throws {
        let store = MockDaemonStore()
        store.configOnDisk = HodorConfig(enabled: false, lowBatteryThreshold: 15, recoveryBatteryThreshold: 20)
        store.saveConfigHook = { cfg in
            store.configOnDisk = cfg
            throw StateStoreError.postCommitSyncFailure(operation: "fsync(parentDir)", code: EIO)
        }
        let pmset = MockPmset()
        pmset.actual = false

        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner.loadInitialStateOnWorkQueue()
        let (ok, _) = syncCall { cb in
            runner.handleSetBatteryThresholds(low: 25, recovery: 35, completion: cb)
        }
        #expect(ok == false)
        #expect(store.configOnDisk?.lowBatteryThreshold == 25)
        #expect(store.configOnDisk?.recoveryBatteryThreshold == 35)

        // Verify in-memory lastKnownValidConfig was synced even when subsequent disk read fails.
        store.loadConfigHook = { .ioError("Simulated EIO") }
        let sem = DispatchSemaphore(value: 0)
        final class DataBox: @unchecked Sendable { var data: Data? }
        let dataBox = DataBox()
        runner.handleGetStatusData { d in dataBox.data = d; sem.signal() }
        _ = sem.wait(timeout: .now() + 2.0)
        let snap1 = try HodorJSONCoding.makeDecoder().decode(HodorStatusSnapshot.self, from: #require(dataBox.data))
        #expect(snap1.lowBatteryThreshold == 25)
        #expect(snap1.recoveryBatteryThreshold == 35)

        // Part 2: Active-session enable PostCommitError + failed rollback preserves pendingRollbackConfig,
        // blocks threshold updates, serves rolled-back config in status, and recovers on retry.
        let store2 = MockDaemonStore()
        let origDeadline = Date().addingTimeInterval(1800)
        let origCfg = HodorConfig(enabled: true, deadline: origDeadline, untilUnplug: false, sessionBootID: "BOOT-1")
        store2.configOnDisk = origCfg
        store2.stateOnDisk = PersistedState(ownedByHodor: true, originalDisableSleep: false, bootID: "BOOT-1")
        let pmset2 = MockPmset()
        pmset2.actual = true

        let runner2 = DaemonRunner(
            store: store2,
            pmset: pmset2,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner2.loadInitialStateOnWorkQueue()
        runner2.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: true, percent: 90, isValid: true), thermal: .nominal)

        var saveAttempt = 0
        store2.saveConfigHook = { cfg in
            saveAttempt += 1
            if saveAttempt == 1 {
                // Rejected new config (untilUnplug=true) lands on disk with PostCommitError.
                store2.configOnDisk = cfg
                throw StateStoreError.postCommitSyncFailure(operation: "fsync(parentDir)", code: EIO)
            }
            // Rollback write fails pre-commit -> pendingRollbackConfig must stay active.
            throw StateStoreError.posixFailure(operation: "rename", code: EIO)
        }

        // Record EVERY intermediate saveState while pendingRollbackConfig is unresolved to ensure
        // no intermediate reconcile write ever clears pendingConfigReset on disk (P1-01).
        var recordedStateWrites: [PersistedState] = []
        store2.saveStateHook = { state in
            recordedStateWrites.append(state)
        }

        let (enOK, _) = syncCall { cb in
            runner2.handleSetEnabled(true, durationSeconds: 0, untilUnplug: true, completion: cb)
        }
        #expect(enOK == false)
        #expect(runner2.currentStateForTesting().hasRetryTimer == true)
        #expect(!recordedStateWrites.isEmpty)
        #expect(recordedStateWrites.allSatisfy { $0.pendingConfigReset == true })

        // Threshold updates must be rejected while pendingRollbackConfig is unresolved.
        let (thrOK, _) = syncCall { cb in
            runner2.handleSetBatteryThresholds(low: 20, recovery: 30, completion: cb)
        }
        #expect(thrOK == false)

        // Status read must report rolled-back config (untilUnplug == false) rather than rejected disk config.
        let sem2 = DispatchSemaphore(value: 0)
        let dataBox2 = DataBox()
        runner2.handleGetStatusData { d in dataBox2.data = d; sem2.signal() }
        _ = sem2.wait(timeout: .now() + 2.0)
        let snap2 = try HodorJSONCoding.makeDecoder().decode(HodorStatusSnapshot.self, from: #require(dataBox2.data))
        #expect(snap2.untilUnplug == false)

        // Verify crash-guard was persisted on disk while pendingRollbackConfig is unresolved.
        #expect(store2.stateOnDisk?.pendingConfigReset == true)
        #expect(store2.stateOnDisk?.pendingRestoreTarget == false)

        // Graceful shutdown while rollback still fails MUST preserve pendingConfigReset=true on disk
        // so a same-boot restart resets the rejected Until Unplug config instead of re-activating it.
        let shutdownStore = MockDaemonStore()
        shutdownStore.configOnDisk = origCfg
        shutdownStore.stateOnDisk = PersistedState(ownedByHodor: true, originalDisableSleep: false, bootID: "BOOT-1")
        let shutdownPmset = MockPmset()
        shutdownPmset.actual = true
        let shutdownRunner = DaemonRunner(
            store: shutdownStore,
            pmset: shutdownPmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        shutdownRunner.loadInitialStateOnWorkQueue()
        shutdownRunner.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: true, percent: 90, isValid: true), thermal: .nominal)
        var shutdownSaveAttempt = 0
        shutdownStore.saveConfigHook = { cfg in
            shutdownSaveAttempt += 1
            if shutdownSaveAttempt == 1 {
                shutdownStore.configOnDisk = cfg
                throw StateStoreError.postCommitSyncFailure(operation: "fsync(parentDir)", code: EIO)
            }
            throw StateStoreError.posixFailure(operation: "rename", code: EIO)
        }
        let (shutEnOK, _) = syncCall { cb in
            shutdownRunner.handleSetEnabled(true, durationSeconds: 0, untilUnplug: true, completion: cb)
        }
        #expect(shutEnOK == false)
        shutdownRunner.performGracefulShutdownCleanupForTesting()
        #expect(shutdownPmset.actual == false)
        #expect(shutdownStore.stateOnDisk?.pendingConfigReset == true)

        // Simulate same-boot restart once config storage recovers: MUST reset rejected config, never activate it!
        shutdownStore.saveConfigHook = nil
        let restartedSameBoot = DaemonRunner(
            store: shutdownStore,
            pmset: shutdownPmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        restartedSameBoot.loadInitialStateOnWorkQueue()
        restartedSameBoot.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: true, percent: 90, isValid: true), thermal: .nominal)
        _ = restartedSameBoot.reconcileNowForTesting()
        #expect(shutdownStore.configOnDisk?.enabled == false)
        #expect(shutdownPmset.actual == false)

        // Once storage recovers on runner2, reconcile commits the rolled-back original config and clears the on-disk crash guard.
        store2.saveStateHook = nil
        store2.saveConfigHook = nil
        _ = runner2.reconcileNowForTesting()
        #expect(store2.configOnDisk?.untilUnplug == false)
        #expect(store2.configOnDisk?.enabled == true)
        #expect(store2.stateOnDisk?.pendingConfigReset == false)
        #expect(store2.stateOnDisk?.pendingRestoreTarget == nil)
    }

    @Test("v1.0.5 P1-05: handleRestoreAndReset refreshes live telemetry and completes across Step 3 PostCommitError")
    func testRestoreAndResetPostCommitAndLiveTelemetry() {
        let store = MockDaemonStore()
        store.configOnDisk = HodorConfig(enabled: true, lowBatteryThreshold: 15, recoveryBatteryThreshold: 20, sessionBootID: "BOOT-1")
        store.stateOnDisk = PersistedState(ownedByHodor: true, originalDisableSleep: false, lowBatteryLatched: true, bootID: "BOOT-1")

        var failConfigPostCommit = true
        store.saveConfigHook = { cfg in
            store.configOnDisk = cfg
            if failConfigPostCommit {
                failConfigPostCommit = false
                throw StateStoreError.postCommitSyncFailure(operation: "fsync(parentDir)", code: EIO)
            }
        }
        let pmset = MockPmset()
        pmset.actual = true

        // Live telemetry has recovered (AC 80%, nominal thermal), even though cached telemetry was stale low battery.
        let runner = DaemonRunner(
            store: store,
            pmset: pmset,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 80, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner.loadInitialStateOnWorkQueue()
        runner.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: false, percent: 10, isValid: true), thermal: .serious)

        let (ok, _) = syncCall { cb in
            runner.handleRestoreAndReset(completion: cb)
        }
        #expect(ok == false) // Step 3 threw PostCommitError
        #expect(pmset.actual == false)
        #expect(store.configOnDisk?.enabled == false)
        // Step 4 refreshed live telemetry so latches cleared!
        let st = runner.currentStateForTesting().state
        #expect(st.lowBatteryLatched == false)
        #expect(st.thermalLatched == false)
        #expect(st.ownedByHodor == false)
    }

    @Test("v1.0.5 P1-06: recoveryRequired with expired deadline does not spin retryTimer; failed prepareUninstall restores deadlineTimer")
    func testTimerBackoffAndPrepareUninstallRecovery() {
        // 1. recoveryRequired + expired deadline must not arm retryTimer or deadlineTimer.
        let store1 = MockDaemonStore()
        store1.configOnDisk = HodorConfig(enabled: true, deadline: Date().addingTimeInterval(-60), sessionBootID: "BOOT-1")
        store1.stateOnDisk = PersistedState(recoveryRequired: true, lastError: "Corrupt state.json")
        let pmset1 = MockPmset()
        pmset1.actual = false

        let runner1 = DaemonRunner(
            store: store1,
            pmset: pmset1,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner1.loadInitialStateOnWorkQueue()
        _ = runner1.reconcileNowForTesting()
        let snap1 = runner1.currentStateForTesting()
        #expect(snap1.hasDeadlineTimer == false)
        #expect(snap1.hasRetryTimer == false)

        // 2. Failed prepareUninstall on active timed hold re-arms deadlineTimer.
        let store2 = MockDaemonStore()
        store2.configOnDisk = HodorConfig(enabled: true, deadline: Date().addingTimeInterval(3600), sessionBootID: "BOOT-1")
        let pmset2 = MockPmset()
        pmset2.actual = false

        let runner2 = DaemonRunner(
            store: store2,
            pmset: pmset2,
            bootIDProvider: { "BOOT-1" },
            displayProbe: { .noExternal },
            lidProvider: { .open },
            powerProvider: { PowerSnapshot(onAC: true, percent: 90, isValid: true) },
            thermalProvider: { .nominal }
        )
        runner2.setTelemetryForTesting(lid: .open, power: PowerSnapshot(onAC: true, percent: 90, isValid: true), thermal: .nominal)
        _ = runner2.reconcileNowForTesting()
        #expect(runner2.currentStateForTesting().hasDeadlineTimer == true)

        // Force prepareUninstall to fail during setSleepDisabled(false)
        pmset2.setHook = { disable in
            if !disable {
                throw PmsetError.verificationFailed(expected: false, actual: true)
            }
        }
        let (ok, _) = syncCall { cb in
            runner2.handlePrepareUninstall(completion: cb)
        }
        #expect(ok == false)
        #expect(runner2.currentStateForTesting().hasDeadlineTimer == true)
    }

    @Test("v1.0.5 P1-10: XPCServer stop() rejects new connections and enforces maxConnections cap")
    func testXPCServerStopAndConnectionLimit() {
        final class DummyHandler: XPCCommandHandling, @unchecked Sendable {
            func handleGetStatusData(completion: @escaping @Sendable (Data?) -> Void) { completion(Data()) }
            func handleSetEnabled(_ enabled: Bool, durationSeconds: Double, untilUnplug: Bool, completion: @escaping @Sendable (Bool, String?) -> Void) { completion(true, nil) }
            func handleSetBatteryThresholds(low: Int, recovery: Int, completion: @escaping @Sendable (Bool, String?) -> Void) { completion(true, nil) }
            func handleRestoreAndReset(completion: @escaping @Sendable (Bool, String?) -> Void) { completion(true, nil) }
            func handlePrepareUninstall(completion: @escaping @Sendable (Bool, String?) -> Void) { completion(true, nil) }
        }

        let handler = DummyHandler()
        let anonListener = NSXPCListener.anonymous()
        let server = XPCServer(anonymousListener: anonListener, maxConnections: 2, handler: handler)
        server.start()
        #expect(server.hasObservers == false)
        #expect(server.activeConnectionCount == 0)

        let endpoint = anonListener.endpoint
        var clients: [NSXPCConnection] = []
        for _ in 0..<3 {
            let conn = NSXPCConnection(listenerEndpoint: endpoint)
            conn.remoteObjectInterface = HodorXPCInterface.daemonInterface()
            conn.resume()
            clients.append(conn)
        }

        // Trigger messages so the listener processes accept callbacks.
        let sem = DispatchSemaphore(value: 0)
        for conn in clients {
            let proxy = conn.remoteObjectProxyWithErrorHandler { _ in sem.signal() } as? HodorDaemonXPCProtocol
            proxy?.getStatus { _ in sem.signal() }
        }
        for _ in 0..<3 {
            _ = sem.wait(timeout: .now() + 2.0)
        }
        #expect(server.activeConnectionCount == 2)

        server.stop()
        #expect(server.activeConnectionCount == 0)
        #expect(server.hasObservers == false)

        // New connection after stop() must fail immediately.
        let postStopConn = NSXPCConnection(listenerEndpoint: endpoint)
        postStopConn.remoteObjectInterface = HodorXPCInterface.daemonInterface()
        postStopConn.resume()
        let postSem = DispatchSemaphore(value: 0)
        final class FlagBox: @unchecked Sendable { var failed = false }
        let flag = FlagBox()
        let proxy = postStopConn.remoteObjectProxyWithErrorHandler { _ in
            flag.failed = true
            postSem.signal()
        } as? HodorDaemonXPCProtocol
        proxy?.getStatus { _ in postSem.signal() }
        _ = postSem.wait(timeout: .now() + 2.0)
        #expect(flag.failed == true)
        #expect(server.activeConnectionCount == 0)

        for conn in clients { conn.invalidate() }
        postStopConn.invalidate()
    }
}
