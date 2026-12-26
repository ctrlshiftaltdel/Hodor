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
}
