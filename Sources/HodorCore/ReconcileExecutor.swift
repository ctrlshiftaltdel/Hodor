import Foundation

public protocol StateStoring: Sendable {
    func saveState(_ state: PersistedState) throws
    func loadConfig() -> HodorConfig
    func loadConfigResult() -> ConfigLoadResult
    func saveConfig(_ config: HodorConfig) throws
}

public extension StateStoring {
    func loadConfigResult() -> ConfigLoadResult {
        .valid(loadConfig())
    }
}

public protocol PowerControlling: Sendable {
    func readSleepDisabled() -> Bool?
    func setSleepDisabled(_ disabled: Bool) throws
    func displaySleepNow() throws
    func systemSleepNow() throws
}

public struct ExecutionOutcome: Sendable, Equatable {
    public let finalState: PersistedState
    public let succeeded: Bool
    public let needsRetry: Bool
    public let errorMessage: String?
    /// Authoritative `SleepDisabled` value verified during this execution (either via `setSleepDisabled`
    /// readback or initial observation), avoiding redundant `pmset` calls (P1-R4-08, P1-R4-09).
    public let verifiedSleepDisabled: Bool?
    /// True when `.resetConfigToDisabled` committed `enabled=false` to primary `config.json` (P1-R6-02).
    public let configResetCommitted: Bool

    public init(
        finalState: PersistedState,
        succeeded: Bool,
        needsRetry: Bool,
        errorMessage: String?,
        verifiedSleepDisabled: Bool? = nil,
        configResetCommitted: Bool = false
    ) {
        self.finalState = finalState
        self.succeeded = succeeded
        self.needsRetry = needsRetry
        self.errorMessage = errorMessage
        self.verifiedSleepDisabled = verifiedSleepDisabled
        self.configResetCommitted = configResetCommitted
    }
}

/// Transactional executor for `ReconcileAction` sequences (P0-R3-01..04, P0-R4-01..03, P1-R4-05, P1-R4-06, P1-R4-11).
public enum ReconcileExecutor {
    public static func execute(
        currentState: PersistedState,
        result: ReconcileResult,
        store: StateStoring,
        power: PowerControlling,
        initialActual: Bool? = nil,
        now: Date = Date(),
        fallbackResetConfig: HodorConfig? = nil,
        canExecuteEmergencySleep: (() -> Bool)? = nil,
        canExecuteDisplaySleep: (() -> Bool)? = nil
    ) -> ExecutionOutcome {
        var liveState = currentState
        var needsRetry = result.readbackUnavailable
        var lastError: String?
        var verifiedActual = initialActual
        var configResetCommitted = false

        for action in result.actions {
            switch action {
            case .persistState(let targetState):
                // Validate invariants BEFORE writing any recovery document (P0-R4-01).
                if let invariantErr = targetState.validateInvariants() {
                    let msg = "Refused to persist invalid state: \(invariantErr)"
                    liveState.lastError = msg
                    return ExecutionOutcome(
                        finalState: liveState,
                        succeeded: false,
                        needsRetry: liveState.ownedByHodor || liveState.pendingRestoreTarget != nil || liveState.pendingConfigReset,
                        errorMessage: msg,
                        verifiedSleepDisabled: verifiedActual,
                        configResetCommitted: configResetCommitted
                    )
                }

                do {
                    try store.saveState(targetState)
                    let prevEmergencyCompleted = liveState.emergencySleepCompletedInProcess
                    liveState = targetState
                    liveState.pendingIntentUncommitted = false
                    liveState.durableOwnershipEstablished = targetState.ownedByHodor
                    liveState.ownershipSyncPending = false
                    liveState.emergencySleepCompletedInProcess = targetState.pendingEmergencySleep ? prevEmergencyCompleted : false
                } catch {
                    let msg = "Failed to persist state: \(error.localizedDescription)"
                    let isPostCommit = (error as? PostCommitError)?.isPostCommitFailure ?? false
                    let isEmergencySafetyRelease = (targetState.lowBatteryLatched || targetState.thermalLatched)
                        && liveState.durableOwnershipEstablished
                        && targetState.pendingRestoreTarget != nil
                        && targetState.pendingRestoreTarget == liveState.originalDisableSleep
                    // P0-04: Allow reboot recovery from an older boot session to restore SleepDisabled=0
                    // even under sustained storage failure (ENOSPC/EIO) when durable ownership is established.
                    let isRebootSafetyRelease = result.isRebootRecovery
                        && liveState.durableOwnershipEstablished
                        && targetState.pendingRestoreTarget == false
                        && targetState.pendingRestoreTarget == liveState.originalDisableSleep
                    let isPendingReleaseOrReset = targetState.pendingRestoreTarget != nil
                        || targetState.pendingConfigReset
                        || targetState.pendingEmergencySleep

                    if isPostCommit {
                        // Primary file on disk ALREADY contains `targetState` (P1-R4-05, P0-R5-01, P1-R5-01, P1-02).
                        // Sync in-memory state with primary disk and mark `ownershipSyncPending` when acquiring ownership
                        // so subsequent reconciles complete fsync/backup BEFORE issuing SleepDisabled=1.
                        let prevEmergencyCompleted = liveState.emergencySleepCompletedInProcess
                        liveState = targetState
                        liveState.durableOwnershipEstablished = targetState.ownedByHodor
                        liveState.ownershipSyncPending = targetState.ownedByHodor
                        liveState.emergencySleepCompletedInProcess = targetState.pendingEmergencySleep ? prevEmergencyCompleted : false
                        liveState.pendingIntentUncommitted = false
                        liveState.lastError = msg
                        needsRetry = true
                        lastError = msg
                        if isEmergencySafetyRelease || isRebootSafetyRelease || isPendingReleaseOrReset {
                            // Never deadlock emergency/reboot safety release or pending restores/resets on backup/fsync errors.
                            continue
                        }
                        return ExecutionOutcome(
                            finalState: liveState,
                            succeeded: false,
                            needsRetry: true,
                            errorMessage: msg,
                            verifiedSleepDisabled: verifiedActual,
                            configResetCommitted: configResetCommitted
                        )
                    }

                    // Pre-commit persistence failure.
                    if isEmergencySafetyRelease || isRebootSafetyRelease {
                        // P0-R4-03 & P0-04: Durable ownership of `originalDisableSleep` is already established on disk.
                        // Do NOT trap the MacBook with SleepDisabled=1 under sustained storage failure during
                        // low-battery/thermal emergency or post-reboot recovery — record retry intent and proceed to release!
                        liveState.pendingRestoreTarget = targetState.pendingRestoreTarget
                        if targetState.pendingConfigReset {
                            liveState.pendingConfigReset = true
                        }
                        if targetState.pendingEmergencySleep && !liveState.emergencySleepCompletedInProcess {
                            liveState.pendingEmergencySleep = true
                        }
                        liveState.lowBatteryLatched = targetState.lowBatteryLatched
                        liveState.thermalLatched = targetState.thermalLatched
                        liveState.pendingIntentUncommitted = true
                        liveState.lastError = msg
                        needsRetry = true
                        lastError = msg
                        continue
                    }

                    let isRecoveryIntent = targetState.pendingRestoreTarget != nil
                        || targetState.pendingConfigReset
                        || targetState.pendingEmergencySleep
                        || targetState.manualRecoveryInProgress
                        || liveState.ownedByHodor
                        || liveState.pendingRestoreTarget != nil
                        || liveState.pendingConfigReset
                        || liveState.pendingEmergencySleep
                        || liveState.manualRecoveryInProgress
                    if isRecoveryIntent {
                        if let pendingTarget = targetState.pendingRestoreTarget {
                            liveState.pendingRestoreTarget = pendingTarget
                        }
                        if targetState.pendingConfigReset {
                            liveState.pendingConfigReset = true
                        }
                        if targetState.pendingEmergencySleep && !liveState.emergencySleepCompletedInProcess {
                            liveState.pendingEmergencySleep = true
                        }
                        if targetState.manualRecoveryInProgress {
                            liveState.manualRecoveryInProgress = true
                        }
                        if let verifiedTarget = targetState.uninstallVerifiedTarget {
                            liveState.uninstallVerifiedTarget = verifiedTarget
                        }
                        liveState.lowBatteryLatched = targetState.lowBatteryLatched
                        liveState.thermalLatched = targetState.thermalLatched
                        liveState.pendingIntentUncommitted = true
                    }
                    liveState.lastError = msg
                    return ExecutionOutcome(
                        finalState: liveState,
                        succeeded: false,
                        needsRetry: isRecoveryIntent || result.readbackUnavailable,
                        errorMessage: msg,
                        verifiedSleepDisabled: verifiedActual,
                        configResetCommitted: configResetCommitted
                    )
                }

            case .setSleepDisabled(let disable):
                do {
                    try power.setSleepDisabled(disable)
                    verifiedActual = disable
                } catch {
                    let msg = "Failed to set SleepDisabled=\(disable ? 1 : 0): \(error.localizedDescription)"
                    liveState.lastError = msg
                    liveState.updatedAt = now
                    verifiedActual = nil
                    if disable && liveState.ownedByHodor {
                        liveState.pendingRestoreTarget = liveState.originalDisableSleep ?? false
                    }
                    do {
                        if liveState.validateInvariants() == nil {
                            try store.saveState(liveState)
                            liveState.pendingIntentUncommitted = false
                        }
                    } catch {
                        let isPostCommit = (error as? PostCommitError)?.isPostCommitFailure ?? false
                        liveState.pendingIntentUncommitted = isPostCommit ? false : (liveState.pendingRestoreTarget != nil)
                    }
                    let shouldRetry = (liveState.pendingRestoreTarget != nil) || !disable
                    return ExecutionOutcome(
                        finalState: liveState,
                        succeeded: false,
                        needsRetry: shouldRetry,
                        errorMessage: msg,
                        verifiedSleepDisabled: nil,
                        configResetCommitted: configResetCommitted
                    )
                }

            case .resetConfigToDisabled:
                var cfg: HodorConfig
                switch store.loadConfigResult() {
                case .valid(let loaded):
                    cfg = loaded
                case .missing, .corrupt, .ioError:
                    // P1-R10-01: Preserve any caller-supplied cached custom thresholds during config reset.
                    cfg = fallbackResetConfig ?? HodorConfig()
                }
                cfg.enabled = false
                cfg.deadline = nil
                cfg.untilUnplug = false
                cfg.sessionBootID = nil
                cfg.updatedAt = now
                do {
                    try store.saveConfig(cfg)
                    configResetCommitted = true
                } catch {
                    if (error as? PostCommitError)?.isPostCommitFailure == true {
                        configResetCommitted = true
                    }
                    let msg = "Failed to reset config: \(error.localizedDescription)"
                    liveState.pendingConfigReset = true
                    if liveState.ownedByHodor && liveState.pendingRestoreTarget == nil {
                        liveState.pendingRestoreTarget = liveState.originalDisableSleep ?? false
                    }
                    liveState.lastError = msg
                    liveState.updatedAt = now
                    do {
                        if liveState.validateInvariants() == nil {
                            try store.saveState(liveState)
                            liveState.pendingIntentUncommitted = false
                        }
                    } catch {
                        let isPostCommit = (error as? PostCommitError)?.isPostCommitFailure ?? false
                        liveState.pendingIntentUncommitted = !isPostCommit
                    }
                    return ExecutionOutcome(
                        finalState: liveState,
                        succeeded: false,
                        needsRetry: true,
                        errorMessage: msg,
                        verifiedSleepDisabled: verifiedActual,
                        configResetCommitted: configResetCommitted
                    )
                }

            case .displaySleepNow:
                // P1-04: Revalidate live lid-closed and built-in-only display state immediately before displaysleepnow.
                if let check = canExecuteDisplaySleep, !check() {
                    continue
                }
                do {
                    try power.displaySleepNow()
                } catch {
                    lastError = "displaysleepnow failed: \(error.localizedDescription)"
                }

            case .systemSleepNow:
                // P1-R4-06: Never replay emergency sleep if it already succeeded in this process lifetime.
                if liveState.emergencySleepCompletedInProcess {
                    liveState.pendingEmergencySleep = false
                    continue
                }
                // P1-R4-11: Revalidate live lid, power, thermal & session eligibility immediately before sleepnow.
                if let check = canExecuteEmergencySleep, !check() {
                    liveState.pendingEmergencySleep = false
                    continue
                }
                do {
                    try power.systemSleepNow()
                    // P1-R4-06: Record completed emergency sleep in memory BEFORE final cleanup persistence.
                    liveState.emergencySleepCompletedInProcess = true
                    liveState.pendingEmergencySleep = false
                } catch {
                    let msg = "sleepnow failed: \(error.localizedDescription)"
                    liveState.pendingEmergencySleep = true
                    liveState.lastError = msg
                    liveState.updatedAt = now
                    do {
                        if liveState.validateInvariants() == nil {
                            try store.saveState(liveState)
                            liveState.pendingIntentUncommitted = false
                        }
                    } catch {
                        let isPostCommit = (error as? PostCommitError)?.isPostCommitFailure ?? false
                        liveState.pendingIntentUncommitted = !isPostCommit
                    }
                    needsRetry = true
                    lastError = msg
                    return ExecutionOutcome(
                        finalState: liveState,
                        succeeded: false,
                        needsRetry: true,
                        errorMessage: msg,
                        verifiedSleepDisabled: verifiedActual,
                        configResetCommitted: configResetCommitted
                    )
                }
            }
        }

        return ExecutionOutcome(
            finalState: liveState,
            succeeded: lastError == nil,
            needsRetry: needsRetry,
            errorMessage: lastError,
            verifiedSleepDisabled: verifiedActual,
            configResetCommitted: configResetCommitted
        )
    }
}
