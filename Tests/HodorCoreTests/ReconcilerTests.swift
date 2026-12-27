import Foundation
import Testing
@testable import HodorCore

// MARK: - Injectable Test Doubles for Deterministic Fault-Injection

private final class MockStore: StateStoring, @unchecked Sendable {
    var savedStates: [PersistedState] = []
    var config: HodorConfig
    var failStateSaveOnCall: Int?
    var failConfigSave = false
    private var stateSaveCount = 0

    init(config: HodorConfig = HodorConfig()) {
        self.config = config
    }

    func saveState(_ state: PersistedState) throws {
        stateSaveCount += 1
        if failStateSaveOnCall == stateSaveCount {
            throw NSError(domain: "MockStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Disk full"])
        }
        savedStates.append(state)
    }

    func loadConfig() -> HodorConfig { config }

    func saveConfig(_ config: HodorConfig) throws {
        if failConfigSave {
            throw NSError(domain: "MockStore", code: 2, userInfo: [NSLocalizedDescriptionKey: "Config write failed"])
        }
        self.config = config
    }
}

private final class MockPower: PowerControlling, @unchecked Sendable {
    var sleepDisabled: Bool? = false
    var setCalls: [Bool] = []
    var displaySleepCalls = 0
    var systemSleepCalls = 0
    var failSetSleepDisabled = false
    var mutateBeforeFailSet = false
    var failSystemSleep = false

    func readSleepDisabled() -> Bool? { sleepDisabled }

    func setSleepDisabled(_ disabled: Bool) throws {
        setCalls.append(disabled)
        if mutateBeforeFailSet {
            sleepDisabled = disabled
        }
        if failSetSleepDisabled {
            throw NSError(domain: "MockPower", code: 1, userInfo: [NSLocalizedDescriptionKey: "pmset verification failed"])
        }
        sleepDisabled = disabled
    }

    func displaySleepNow() throws {
        displaySleepCalls += 1
    }

    func systemSleepNow() throws {
        systemSleepCalls += 1
        if failSystemSleep {
            throw NSError(domain: "MockPower", code: 2, userInfo: [NSLocalizedDescriptionKey: "sleepnow failed"])
        }
    }
}

@Suite("Hodor Core & Multi-Cycle Fault-Injection Tests")
struct ReconcilerTests {
    private let boot1 = "BOOT-UUID-1111"
    private let boot2 = "BOOT-UUID-2222"

    // MARK: - P0 Regression Tests

    @Test("Enable persists recovery state BEFORE mutating pmset")
    func testEnablePersistsBeforeMutatingPmset() {
        let cfg = HodorConfig(enabled: true, sessionBootID: boot1)
        let res = Reconciler.reconcile(
            state: PersistedState(),
            inputs: ReconcileInputs(
                config: cfg,
                lid: .open,
                lidChanged: false,
                power: PowerSnapshot(onAC: true, percent: 90),
                display: .noExternal,
                sleepDisabledActual: false,
                currentBootID: boot1
            )
        )

        #expect(res.nextState.ownedByHodor == true)
        #expect(res.nextState.originalDisableSleep == false)
        #expect(res.nextState.bootID == boot1)

        let persistIdx = res.actions.firstIndex { if case .persistState = $0 { return true }; return false }
        let setIdx = res.actions.firstIndex { if case .setSleepDisabled(true) = $0 { return true }; return false }
        #expect(persistIdx != nil)
        #expect(setIdx != nil)
        #expect(persistIdx! < setIdx!)
    }

    @Test("P0-R3-01: Failed enable after partial pmset mutation schedules automatic restoration")
    func testFailedEnableCompensatesAndRestores() {
        let cfg = HodorConfig(enabled: true, sessionBootID: boot1)
        let store = MockStore(config: cfg)
        let power = MockPower()
        power.sleepDisabled = false
        power.mutateBeforeFailSet = true
        power.failSetSleepDisabled = true

        let res1 = Reconciler.reconcile(
            state: PersistedState(),
            inputs: ReconcileInputs(
                config: cfg,
                lid: .open,
                lidChanged: false,
                power: PowerSnapshot(onAC: true, percent: 90),
                display: .noExternal,
                sleepDisabledActual: false,
                currentBootID: boot1
            )
        )
        let out1 = ReconcileExecutor.execute(currentState: PersistedState(), result: res1, store: store, power: power)
        #expect(out1.succeeded == false)
        #expect(out1.needsRetry == true)
        #expect(out1.finalState.pendingRestoreTarget == false)
        #expect(power.sleepDisabled == true)

        // Rollback config to off and reconcile next cycle -> restores SleepDisabled=0!
        power.failSetSleepDisabled = false
        power.mutateBeforeFailSet = false
        let offCfg = HodorConfig(enabled: false)
        let res2 = Reconciler.reconcile(
            state: out1.finalState,
            inputs: ReconcileInputs(
                config: offCfg,
                lid: .open,
                lidChanged: false,
                power: PowerSnapshot(onAC: true, percent: 90),
                display: .noExternal,
                sleepDisabledActual: true,
                currentBootID: boot1
            )
        )
        let out2 = ReconcileExecutor.execute(currentState: out1.finalState, result: res2, store: store, power: power)
        #expect(out2.succeeded == true)
        #expect(out2.finalState.ownedByHodor == false)
        #expect(out2.finalState.pendingRestoreTarget == nil)
        #expect(power.sleepDisabled == false)
    }

    @Test("P0-R3-02: Failed safety persistence preserves latch AND retries emergency sleep while danger continues")
    func testSafetyReleasePersistenceFailureRetriesEmergencySleep() {
        let cfg = HodorConfig(enabled: true, sessionBootID: boot1)
        let owned = PersistedState(ownedByHodor: true, originalDisableSleep: false, bootID: boot1)
        let res1 = Reconciler.reconcile(
            state: owned,
            inputs: ReconcileInputs(
                config: cfg,
                lid: .closed,
                lidChanged: false,
                power: PowerSnapshot(onAC: false, percent: 12),
                display: .noExternal,
                sleepDisabledActual: true,
                currentBootID: boot1
            )
        )

        let store = MockStore(config: cfg)
        store.failStateSaveOnCall = 1
        let power = MockPower()
        power.sleepDisabled = true

        let out1 = ReconcileExecutor.execute(currentState: owned, result: res1, store: store, power: power)
        #expect(out1.succeeded == false)
        #expect(out1.needsRetry == true)
        #expect(out1.finalState.lowBatteryLatched == true)
        #expect(out1.finalState.pendingRestoreTarget == false)
        #expect(out1.finalState.pendingEmergencySleep == true)
        #expect(out1.finalState.pendingIntentUncommitted == true)

        // Next cycle: storage recovers, battery still 12%, lid still closed -> persists FIRST, restores 0, calls sleepnow, keeps config enabled!
        store.failStateSaveOnCall = nil
        let res2 = Reconciler.reconcile(
            state: out1.finalState,
            inputs: ReconcileInputs(
                config: cfg,
                lid: .closed,
                lidChanged: false,
                power: PowerSnapshot(onAC: false, percent: 12),
                display: .noExternal,
                sleepDisabledActual: true,
                currentBootID: boot1
            )
        )
        let persistIdx = res2.actions.firstIndex { if case .persistState = $0 { return true }; return false }
        let setIdx = res2.actions.firstIndex { if case .setSleepDisabled(false) = $0 { return true }; return false }
        #expect(persistIdx != nil && setIdx != nil && persistIdx! < setIdx!)
        #expect(res2.actions.contains(.systemSleepNow))
        #expect(!res2.actions.contains(.resetConfigToDisabled))

        let out2 = ReconcileExecutor.execute(currentState: out1.finalState, result: res2, store: store, power: power)
        #expect(out2.succeeded == true)
        #expect(power.sleepDisabled == false)
        #expect(power.systemSleepCalls == 1)
        #expect(store.config.enabled == true)
    }

    @Test("P1-R3-01: Emergency sleep is suppressed after AC recovery, thermal recovery, maintenance, or manual off")
    func testEmergencySleepSuppressedWhenNoLongerEligible() {
        let cfg = HodorConfig(enabled: true, sessionBootID: boot1)
        let pending = PersistedState(
            ownedByHodor: true,
            originalDisableSleep: false,
            lowBatteryLatched: true,
            bootID: boot1,
            pendingRestoreTarget: false,
            pendingEmergencySleep: true
        )

        // 1. AC reconnected at 80% -> restores 0, does NOT call systemSleepNow!
        let rAC = Reconciler.reconcile(
            state: pending,
            inputs: ReconcileInputs(
                config: cfg,
                lid: .closed,
                lidChanged: false,
                power: PowerSnapshot(onAC: true, percent: 80),
                display: .noExternal,
                sleepDisabledActual: true,
                currentBootID: boot1
            )
        )
        #expect(rAC.actions.contains(.setSleepDisabled(false)))
        #expect(!rAC.actions.contains(.systemSleepNow))

        // 2. Maintenance mode -> restores 0, does NOT call systemSleepNow!
        let rMaint = Reconciler.reconcile(
            state: pending,
            inputs: ReconcileInputs(
                config: cfg,
                lid: .closed,
                lidChanged: false,
                power: PowerSnapshot(onAC: false, percent: 12),
                display: .noExternal,
                sleepDisabledActual: true,
                currentBootID: boot1,
                maintenanceMode: true
            )
        )
        #expect(rMaint.actions.contains(.setSleepDisabled(false)))
        #expect(!rMaint.actions.contains(.systemSleepNow))

        // 3. Disabled config with outstanding ownership -> restores 0, does NOT call systemSleepNow!
        let owned = PersistedState(ownedByHodor: true, originalDisableSleep: false, bootID: boot1)
        let rOff = Reconciler.reconcile(
            state: owned,
            inputs: ReconcileInputs(
                config: HodorConfig(enabled: false),
                lid: .closed,
                lidChanged: false,
                power: PowerSnapshot(onAC: false, percent: 12),
                display: .noExternal,
                thermal: .critical,
                sleepDisabledActual: true,
                currentBootID: boot1
            )
        )
        #expect(rOff.actions.contains(.setSleepDisabled(false)))
        #expect(!rOff.actions.contains(.systemSleepNow))
    }

    @Test("P1-R3-02: Unowned reboot config reset commits cleared pendingConfigReset to disk")
    func testUnownedRebootResetPersistsClearedState() {
        let cfg = HodorConfig(enabled: true, sessionBootID: boot1)
        let store = MockStore(config: cfg)
        let power = MockPower()

        let res = Reconciler.reconcile(
            state: PersistedState(),
            inputs: ReconcileInputs(
                config: cfg,
                lid: .open,
                lidChanged: false,
                power: PowerSnapshot(onAC: true, percent: 90),
                display: .noExternal,
                sleepDisabledActual: false,
                currentBootID: boot2
            )
        )
        let out = ReconcileExecutor.execute(currentState: PersistedState(), result: res, store: store, power: power)
        #expect(out.succeeded == true)
        #expect(out.finalState.pendingConfigReset == false)
        #expect(store.savedStates.last?.pendingConfigReset == false)
        #expect(store.config.enabled == false)
        #expect(out.finalState.isSemanticallyEqual(to: res.nextState))
    }

    @Test("P1-R3-03: Repeated sleepnow failures preserve config and retry intent")
    func testRepeatedEmergencySleepFailuresPreserveConfig() {
        let cfg = HodorConfig(enabled: true, sessionBootID: boot1)
        let owned = PersistedState(ownedByHodor: true, originalDisableSleep: false, bootID: boot1)
        let store = MockStore(config: cfg)
        let power = MockPower()
        power.sleepDisabled = true
        power.failSystemSleep = true

        let res1 = Reconciler.reconcile(
            state: owned,
            inputs: ReconcileInputs(config: cfg, lid: .closed, lidChanged: false, power: PowerSnapshot(onAC: false, percent: 12), display: .noExternal, sleepDisabledActual: true, currentBootID: boot1)
        )
        let out1 = ReconcileExecutor.execute(currentState: owned, result: res1, store: store, power: power)
        #expect(out1.needsRetry == true)
        #expect(out1.finalState.pendingEmergencySleep == true)
        #expect(store.config.enabled == true)

        // Second cycle: still failing sleepnow -> config stays enabled, retry still requested!
        let res2 = Reconciler.reconcile(
            state: out1.finalState,
            inputs: ReconcileInputs(config: store.config, lid: .closed, lidChanged: false, power: PowerSnapshot(onAC: false, percent: 11), display: .noExternal, sleepDisabledActual: false, currentBootID: boot1)
        )
        let out2 = ReconcileExecutor.execute(currentState: out1.finalState, result: res2, store: store, power: power)
        #expect(out2.needsRetry == true)
        #expect(out2.finalState.pendingEmergencySleep == true)
        #expect(store.config.enabled == true)
    }

    @Test("P0-R3-04 & P1-R3-06: Uncommitted manual recovery persists before pmset and clears recoveryRequired")
    func testManualRecoveryRetryPersistsFirstAndClearsRecoveryRequired() {
        let cfg = HodorConfig(enabled: true, sessionBootID: boot1)
        let stuck = PersistedState(
            pendingRestoreTarget: false,
            pendingConfigReset: true,
            recoveryRequired: true,
            manualRecoveryInProgress: true,
            pendingIntentUncommitted: true
        )
        let res = Reconciler.reconcile(
            state: stuck,
            inputs: ReconcileInputs(config: cfg, lid: .open, lidChanged: false, power: PowerSnapshot(onAC: true, percent: 80), display: .noExternal, sleepDisabledActual: true, currentBootID: boot1)
        )
        let persistIdx = res.actions.firstIndex { if case .persistState = $0 { return true }; return false }
        let setIdx = res.actions.firstIndex { if case .setSleepDisabled(false) = $0 { return true }; return false }
        #expect(persistIdx != nil && setIdx != nil && persistIdx! < setIdx!)

        let store = MockStore(config: cfg)
        let power = MockPower()
        power.sleepDisabled = true
        let out = ReconcileExecutor.execute(currentState: stuck, result: res, store: store, power: power)
        #expect(out.succeeded == true)
        #expect(out.finalState.recoveryRequired == false)
        #expect(out.finalState.manualRecoveryInProgress == false)
        #expect(store.config.enabled == false)
        #expect(power.sleepDisabled == false)
    }

    @Test("P1-R3-09: Maintenance mode preserves original=1 and persists uninstallVerifiedTarget")
    func testMaintenanceModePreservesOriginal1Handoff() {
        let cfg = HodorConfig(enabled: true, sessionBootID: boot1)
        let ownedOrig1 = PersistedState(ownedByHodor: true, originalDisableSleep: true, bootID: boot1)
        let res = Reconciler.reconcile(
            state: ownedOrig1,
            inputs: ReconcileInputs(
                config: cfg,
                lid: .open,
                lidChanged: false,
                power: PowerSnapshot(onAC: true, percent: 90),
                display: .noExternal,
                sleepDisabledActual: true,
                currentBootID: boot1,
                maintenanceMode: true
            )
        )
        let store = MockStore(config: cfg)
        let power = MockPower()
        power.sleepDisabled = true
        let out = ReconcileExecutor.execute(currentState: ownedOrig1, result: res, store: store, power: power)
        #expect(out.succeeded == true)
        #expect(out.finalState.ownedByHodor == false)
        #expect(out.finalState.uninstallVerifiedTarget == true)
        #expect(power.sleepDisabled == true)
    }

    @Test("P0-R3-03: Strict v2 decoding and cross-field invariant validation reject invalid states")
    func testStrictV2DecodingAndInvariants() throws {
        let dec = HodorJSONCoding.makeDecoder()

        // 1. Incomplete v2 document attempting pendingRestoreTarget=true without ownership MUST fail decoding.
        let maliciousV2 = """
        {
          "version": 2,
          "ownedByHodor": false,
          "pendingRestoreTarget": true
        }
        """
        #expect(throws: Error.self) {
            _ = try dec.decode(PersistedState.self, from: Data(maliciousV2.utf8))
        }

        // 2. Complete v2 document with unowned pendingRestoreTarget=true fails validateInvariants().
        let unownedTrueRestore = PersistedState(ownedByHodor: false, pendingRestoreTarget: true)
        #expect(unownedTrueRestore.validateInvariants() != nil)

        // 3. Orphaned originalDisableSleep while unowned fails validateInvariants().
        let orphanedOrig = PersistedState(ownedByHodor: false, originalDisableSleep: false)
        #expect(orphanedOrig.validateInvariants() != nil)

        // 4. Owned state with pendingConfigReset=true and no pendingRestoreTarget fails validateInvariants().
        let ownedResetNoTarget = PersistedState(ownedByHodor: true, originalDisableSleep: false, bootID: boot1, pendingConfigReset: true)
        #expect(ownedResetNoTarget.validateInvariants() != nil)

        // 5. recoveryRequired combined with pendingEmergencySleep fails validateInvariants().
        let corruptRecovery = PersistedState(pendingEmergencySleep: true, recoveryRequired: true)
        #expect(corruptRecovery.validateInvariants() != nil)

        // 6. Schema v1 migration still succeeds cleanly.
        let v1JSON = """
        {
          "version": 1,
          "ownedByHodor": true,
          "originalDisableSleep": false,
          "bootID": "BOOT-V1",
          "updatedAt": "2026-12-26T10:00:00Z"
        }
        """
        let migrated = try dec.decode(PersistedState.self, from: Data(v1JSON.utf8))
        #expect(migrated.version == PersistedState.currentSchemaVersion)
        #expect(migrated.validateInvariants() == nil)
    }

    @Test("P0-01: Clean SIGTERM shutdown followed by reboot does NOT reactivate hold")
    func testCleanShutdownThenRebootDoesNotReactivate() {
        let cfg = HodorConfig(enabled: true, sessionBootID: boot1)
        let cleanState = PersistedState(ownedByHodor: false, originalDisableSleep: nil, bootID: nil)

        let res = Reconciler.reconcile(
            state: cleanState,
            inputs: ReconcileInputs(
                config: cfg,
                lid: .open,
                lidChanged: false,
                power: PowerSnapshot(onAC: true, percent: 100),
                display: .noExternal,
                sleepDisabledActual: false,
                currentBootID: boot2
            )
        )

        #expect(res.nextState.ownedByHodor == false)
        #expect(res.actions.contains(.resetConfigToDisabled))
        #expect(!res.actions.contains(.setSleepDisabled(true)))
    }

    @Test("P0-02: Recovery-required state refuses new holds and never adopts existing 1")
    func testRecoveryRequiredRefusesNewHolds() {
        let cfg = HodorConfig(enabled: true, sessionBootID: boot1)
        let corruptState = PersistedState(recoveryRequired: true, lastError: "Corrupt state.json")

        let res = Reconciler.reconcile(
            state: corruptState,
            inputs: ReconcileInputs(
                config: cfg,
                lid: .open,
                lidChanged: false,
                power: PowerSnapshot(onAC: true, percent: 100),
                display: .noExternal,
                sleepDisabledActual: true,
                currentBootID: boot1
            )
        )

        #expect(res.nextState.ownedByHodor == false)
        #expect(res.actions.isEmpty)
    }

    @Test("P0-04 & P1-R2-01: Failed config reset sets pendingConfigReset and retries across AC reconnect")
    func testFailedConfigResetPersistsPendingConfigResetAcrossReconnect() {
        let now = Date()
        let cfg = HodorConfig(enabled: true, untilUnplug: true, sessionBootID: boot1)
        let owned = PersistedState(ownedByHodor: true, originalDisableSleep: false, bootID: boot1)

        let res = Reconciler.reconcile(
            state: owned,
            inputs: ReconcileInputs(config: cfg, lid: .open, lidChanged: false, power: PowerSnapshot(onAC: false, percent: 80), display: .noExternal, sleepDisabledActual: true, currentBootID: boot1),
            now: now
        )

        let store = MockStore(config: cfg)
        store.failConfigSave = true
        let power = MockPower()
        power.sleepDisabled = true

        let failedOutcome = ReconcileExecutor.execute(currentState: owned, result: res, store: store, power: power, now: now)
        #expect(failedOutcome.succeeded == false)
        #expect(failedOutcome.needsRetry == true)
        #expect(failedOutcome.finalState.pendingConfigReset == true)

        store.failConfigSave = false
        let retryRes = Reconciler.reconcile(
            state: failedOutcome.finalState,
            inputs: ReconcileInputs(config: cfg, lid: .open, lidChanged: false, power: PowerSnapshot(onAC: true, percent: 85), display: .noExternal, sleepDisabledActual: false, currentBootID: boot1),
            now: now.addingTimeInterval(2)
        )
        let retryOutcome = ReconcileExecutor.execute(currentState: failedOutcome.finalState, result: retryRes, store: store, power: power, now: now.addingTimeInterval(2))
        #expect(retryOutcome.succeeded == true)
        #expect(retryOutcome.finalState.pendingConfigReset == false)
        #expect(retryOutcome.finalState.ownedByHodor == false)
        #expect(store.config.enabled == false)
    }

    @Test("P2-R2-01 & P2-03: Fractional ISO-8601 round-trip and DurationParser bounds")
    func testFractionalISO8601AndDurationParser() throws {
        let enc = HodorJSONCoding.makeEncoder()
        let dec = HodorJSONCoding.makeDecoder()
        let fractionalDate = Date(timeIntervalSince1970: 1_798_269_176.456)
        let cfg = HodorConfig(enabled: true, deadline: fractionalDate, updatedAt: fractionalDate)
        let encoded = try enc.encode(cfg)
        let decoded = try dec.decode(HodorConfig.self, from: encoded)
        #expect(abs((decoded.deadline?.timeIntervalSince1970 ?? 0) - fractionalDate.timeIntervalSince1970) < 0.002)

        #expect(DurationParser.parse("30m") == 1800)
        #expect(DurationParser.parse("1.5h") == 5400)
        #expect(DurationParser.parse("0s") == nil)
        #expect(DurationParser.parse("1000h") == nil)
        #expect(DurationParser.validateOptional(Double.infinity) == nil)
        #expect(DurationParser.format(Double.nan) == "0s")
    }

    // MARK: - v1.0.5 P0/P1 Regression Tests

    @Test("v1.0.5 P0-04: Reboot recovery restores SleepDisabled=0 even when state persistence fails with ENOSPC")
    func testRebootRecoveryBypassesPersistentWriteFailure() {
        let cfg = HodorConfig(enabled: true, sessionBootID: boot1)
        let owned = PersistedState(
            ownedByHodor: true,
            originalDisableSleep: false,
            bootID: boot1,
            durableOwnershipEstablished: true
        )

        let res = Reconciler.reconcile(
            state: owned,
            inputs: ReconcileInputs(
                config: cfg,
                lid: .open,
                lidChanged: false,
                power: PowerSnapshot(onAC: true, percent: 85),
                display: .noExternal,
                sleepDisabledActual: true,
                currentBootID: boot2
            )
        )
        #expect(res.isRebootRecovery == true)
        #expect(res.actions.contains(.setSleepDisabled(false)))

        let store = MockStore(config: cfg)
        store.failStateSaveOnCall = 1
        let power = MockPower()
        power.sleepDisabled = true

        let out = ReconcileExecutor.execute(currentState: owned, result: res, store: store, power: power)
        // Must still restore SleepDisabled=0 despite pre-commit state write failure!
        #expect(power.sleepDisabled == false)
        #expect(power.setCalls == [false])
        #expect(out.needsRetry == true)
    }

    @Test("v1.0.5 P1-02: PostCommitError on initial ownership persist forces persistState before setSleepDisabled(true) on round 2")
    func testPostCommitErrorOwnershipSyncPendingReconcilesSafely() {
        struct MockPostCommitError: PostCommitError {
            var isPostCommitFailure: Bool { true }
        }
        final class PostCommitStore: StateStoring, @unchecked Sendable {
            var config: HodorConfig
            var savedStates: [PersistedState] = []
            var throwPostCommitOnce = true

            init(config: HodorConfig) { self.config = config }
            func loadConfig() -> HodorConfig { config }
            func saveConfig(_ config: HodorConfig) throws { self.config = config }
            func saveState(_ state: PersistedState) throws {
                savedStates.append(state)
                if throwPostCommitOnce {
                    throwPostCommitOnce = false
                    throw MockPostCommitError()
                }
            }
        }

        let cfg = HodorConfig(enabled: true, sessionBootID: boot1)
        let store = PostCommitStore(config: cfg)
        let power = MockPower()
        power.sleepDisabled = false

        // Round 1: saveState commits primary then throws PostCommitError -> must NOT call pmset yet, must set ownershipSyncPending=true.
        let res1 = Reconciler.reconcile(
            state: PersistedState(),
            inputs: ReconcileInputs(
                config: cfg,
                lid: .open,
                lidChanged: false,
                power: PowerSnapshot(onAC: true, percent: 90),
                display: .noExternal,
                sleepDisabledActual: false,
                currentBootID: boot1
            )
        )
        let out1 = ReconcileExecutor.execute(currentState: PersistedState(), result: res1, store: store, power: power)
        #expect(out1.succeeded == false)
        #expect(out1.needsRetry == true)
        #expect(out1.finalState.ownedByHodor == true)
        #expect(out1.finalState.ownershipSyncPending == true)
        #expect(power.setCalls.isEmpty)

        // Round 2: Reconciler must emit .persistState BEFORE .setSleepDisabled(true) to repair backup/fsync first.
        let res2 = Reconciler.reconcile(
            state: out1.finalState,
            inputs: ReconcileInputs(
                config: cfg,
                lid: .open,
                lidChanged: false,
                power: PowerSnapshot(onAC: true, percent: 90),
                display: .noExternal,
                sleepDisabledActual: false,
                currentBootID: boot1
            )
        )
        let persistIdx = res2.actions.firstIndex { if case .persistState = $0 { return true }; return false }
        let setIdx = res2.actions.firstIndex { if case .setSleepDisabled(true) = $0 { return true }; return false }
        #expect(persistIdx != nil && setIdx != nil && persistIdx! < setIdx!)

        let out2 = ReconcileExecutor.execute(currentState: out1.finalState, result: res2, store: store, power: power)
        #expect(out2.succeeded == true)
        #expect(out2.finalState.ownershipSyncPending == false)
        #expect(power.sleepDisabled == true)
    }

    @Test("v1.0.5 P1-03: Unavailable SleepDisabled readback schedules retry via readbackUnavailable")
    func testSleepDisabledReadbackUnavailableTriggersRetry() {
        let cfg = HodorConfig(enabled: true, sessionBootID: boot1)
        let res = Reconciler.reconcile(
            state: PersistedState(),
            inputs: ReconcileInputs(
                config: cfg,
                lid: .open,
                lidChanged: false,
                power: PowerSnapshot(onAC: true, percent: 90),
                display: .noExternal,
                sleepDisabledActual: nil,
                currentBootID: boot1
            )
        )
        #expect(res.readbackUnavailable == true)
        #expect(!res.actions.contains(.setSleepDisabled(true)))

        let store = MockStore(config: cfg)
        let power = MockPower()
        power.sleepDisabled = nil
        let out = ReconcileExecutor.execute(currentState: PersistedState(), result: res, store: store, power: power)
        #expect(out.needsRetry == true)

        // Compound failure: readbackUnavailable + pre-commit state write failure must STILL request retry!
        let failingStore = MockStore(config: cfg)
        failingStore.failStateSaveOnCall = 1
        let outCompound = ReconcileExecutor.execute(currentState: PersistedState(), result: res, store: failingStore, power: power)
        #expect(outCompound.succeeded == false)
        #expect(outCompound.needsRetry == true)
    }

    @Test("v1.0.5 P1-04: Display sleep live revalidation suppresses displaySleepNow when lid reopened or external display attached")
    func testDisplaySleepLiveRevalidation() {
        let cfg = HodorConfig(enabled: true, sessionBootID: boot1)
        let owned = PersistedState(ownedByHodor: true, originalDisableSleep: false, bootID: boot1)

        let res = Reconciler.reconcile(
            state: owned,
            inputs: ReconcileInputs(
                config: cfg,
                lid: .closed,
                lidChanged: true,
                power: PowerSnapshot(onAC: true, percent: 90),
                display: .noExternal,
                sleepDisabledActual: true,
                currentBootID: boot1
            )
        )
        #expect(res.actions.contains(.displaySleepNow))

        let store = MockStore(config: cfg)
        let powerSuppressed = MockPower()
        powerSuppressed.sleepDisabled = true
        let outSuppressed = ReconcileExecutor.execute(
            currentState: owned,
            result: res,
            store: store,
            power: powerSuppressed,
            canExecuteDisplaySleep: { false }
        )
        #expect(outSuppressed.succeeded == true)
        #expect(powerSuppressed.displaySleepCalls == 0)

        let powerAllowed = MockPower()
        powerAllowed.sleepDisabled = true
        let outAllowed = ReconcileExecutor.execute(
            currentState: owned,
            result: res,
            store: store,
            power: powerAllowed,
            canExecuteDisplaySleep: { true }
        )
        #expect(outAllowed.succeeded == true)
        #expect(powerAllowed.displaySleepCalls == 1)
    }
}
