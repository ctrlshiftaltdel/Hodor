import Foundation

/// Pure, side-effect-free state reconciliation engine for Hodor.
public enum Reconciler {
    public static func reconcile(
        state currentState: PersistedState,
        inputs: ReconcileInputs,
        now: Date = Date()
    ) -> ReconcileResult {
        var next = currentState
        next.version = PersistedState.currentSchemaVersion
        var actions: [ReconcileAction] = []

        // 0. Boot identity check (P1-02, P2-R2-03, P1-R4-10).
        // Allow both restoration and config-only recovery to complete even when boot identity is unavailable.
        guard let currentBootID = inputs.currentBootID, !currentBootID.isEmpty else {
            next.lastError = "Unable to determine system boot session identity; refusing to hold"
            if next.ownedByHodor || next.pendingRestoreTarget != nil {
                let target = next.pendingRestoreTarget ?? next.originalDisableSleep ?? false
                var pending = next
                pending.pendingRestoreTarget = target
                pending.pendingConfigReset = inputs.config.enabled || pending.pendingConfigReset
                pending.pendingEmergencySleep = false
                pending.pendingIntentUncommitted = false
                pending.updatedAt = now
                actions.append(.persistState(pending))
                actions.append(.setSleepDisabled(target))
                if pending.pendingConfigReset {
                    actions.append(.resetConfigToDisabled)
                }
                next.ownedByHodor = false
                next.originalDisableSleep = nil
                next.bootID = nil
                next.pendingRestoreTarget = nil
                next.pendingConfigReset = false
                next.pendingEmergencySleep = false
                next.pendingIntentUncommitted = false
                next.emergencySleepCompletedInProcess = false
                if next.manualRecoveryInProgress {
                    next.recoveryRequired = false
                    next.manualRecoveryInProgress = false
                }
            } else if next.pendingConfigReset {
                if next.pendingIntentUncommitted {
                    var committed = next
                    committed.pendingIntentUncommitted = false
                    committed.updatedAt = now
                    actions.append(.persistState(committed))
                }
                actions.append(.resetConfigToDisabled)
                next.pendingConfigReset = false
                next.pendingEmergencySleep = false
                next.pendingIntentUncommitted = false
                next.emergencySleepCompletedInProcess = false
                if next.manualRecoveryInProgress {
                    next.recoveryRequired = false
                    next.manualRecoveryInProgress = false
                }
            }
            return finalize(current: currentState, next: next, actions: actions, now: now)
        }

        let ownedBootMismatch = next.ownedByHodor && next.bootID != currentBootID
        let sameBootOwnedHold = next.ownedByHodor && next.bootID == currentBootID
        let configBootMismatch = inputs.config.enabled
            && (inputs.config.sessionBootID == nil || inputs.config.sessionBootID != currentBootID)
        let rebootDetected = ownedBootMismatch || configBootMismatch
        // Safety latches belong to the active boot session: only clear them on an actual cross-boot
        // transition, never when `ownedByHodor` proves we are still on the same boot (P0-R6-01).
        let clearSafetyLatchesForReboot = ownedBootMismatch || (!sameBootOwnedHold && configBootMismatch)

        // Evaluate CURRENT safety telemetry AND session boundaries BEFORE pending restoration (P1-R3-01, P1-R4-02).
        let wasLowBattLatched = next.lowBatteryLatched
        let wasThermalLatched = next.thermalLatched
        let powerTelemetryUnsafe = !inputs.power.isValid || (!inputs.power.onAC && inputs.power.percent == nil)

        if clearSafetyLatchesForReboot {
            next.lowBatteryLatched = false
            next.thermalLatched = false
            next.pendingEmergencySleep = false
        } else {
            if next.lowBatteryLatched {
                let recoveredByAC = inputs.power.isValid && inputs.power.onAC
                let recoveredByPct = !inputs.configUnavailable
                    && inputs.power.isValid
                    && (inputs.power.percent ?? -1) >= inputs.config.recoveryBatteryThreshold
                if recoveredByAC || recoveredByPct {
                    next.lowBatteryLatched = false
                }
            } else if inputs.power.isValid && !inputs.power.onAC,
                      let pct = inputs.power.percent,
                      pct <= inputs.config.lowBatteryThreshold {
                next.lowBatteryLatched = true
            }

            if next.thermalLatched {
                if inputs.thermal == .nominal {
                    next.thermalLatched = false
                }
            } else if inputs.thermal == .serious || inputs.thermal == .critical {
                next.thermalLatched = true
            }
        }

        let justLowBattLatched = !wasLowBattLatched && next.lowBatteryLatched
        let justThermalLatched = !wasThermalLatched && next.thermalLatched

        // Evaluate timed deadline expiration and `--until-unplug` auto-off BEFORE pending restoration (P1-R4-02).
        let deadlineExpired: Bool = {
            guard inputs.config.enabled, let deadline = inputs.config.deadline else { return false }
            return now >= deadline
        }()
        let unpluggedAutoOff: Bool = {
            guard inputs.config.enabled, inputs.config.untilUnplug else { return false }
            return inputs.power.isValid && !inputs.power.onAC
        }()
        let sessionEnded = rebootDetected || deadlineExpired || unpluggedAutoOff || !inputs.config.enabled

        // Clear stale pendingEmergencySleep whenever danger, session, or eligibility no longer holds (P1-R3-01, P1-R4-02, P1-R4-06).
        if sessionEnded
            || inputs.maintenanceMode
            || next.manualRecoveryInProgress
            || next.pendingConfigReset
            || next.emergencySleepCompletedInProcess
            || inputs.lid != .closed
            || (!next.lowBatteryLatched && !next.thermalLatched) {
            next.pendingEmergencySleep = false
        }

        // 1. Pending restoration ALWAYS takes priority over any enable request (P0-03, P0-R3-04, P1-R3-03, P1-R3-06, P1-R4-02).
        if let pendingTarget = next.pendingRestoreTarget {
            let shouldResetConfig = next.pendingConfigReset
                || rebootDetected
                || deadlineExpired
                || unpluggedAutoOff
                || next.manualRecoveryInProgress
                || (inputs.maintenanceMode && inputs.config.enabled)

            // If this pending intent was never durably committed to disk, OR if config reset just became
            // required (e.g., crossed deadline or unplug during retry), persist BEFORE mutating pmset (P0-R3-04, P2-R5-02).
            if next.pendingIntentUncommitted || (shouldResetConfig && !next.pendingConfigReset) {
                var committed = next
                committed.pendingConfigReset = shouldResetConfig
                if shouldResetConfig {
                    committed.pendingEmergencySleep = false
                }
                committed.pendingIntentUncommitted = false
                committed.updatedAt = now
                actions.append(.persistState(committed))
            }

            actions.append(.setSleepDisabled(pendingTarget))
            if shouldResetConfig {
                actions.append(.resetConfigToDisabled)
            }

            // Revalidate emergency sleep eligibility against CURRENT telemetry & session boundaries (P1-R3-01, P1-R4-02, P1-R4-06).
            let emergencyStillValid = next.pendingEmergencySleep
                && !sessionEnded
                && !inputs.maintenanceMode
                && !next.manualRecoveryInProgress
                && !shouldResetConfig
                && !next.emergencySleepCompletedInProcess
                && inputs.lid == .closed
                && pendingTarget == false
                && (next.lowBatteryLatched || next.thermalLatched)
            if emergencyStillValid {
                actions.append(.systemSleepNow)
            }

            var cleared = next
            cleared.ownedByHodor = false
            cleared.originalDisableSleep = nil
            cleared.bootID = nil
            cleared.pendingRestoreTarget = nil
            cleared.pendingConfigReset = false
            cleared.pendingEmergencySleep = false
            cleared.pendingIntentUncommitted = false
            cleared.emergencySleepCompletedInProcess = false
            if cleared.manualRecoveryInProgress {
                cleared.recoveryRequired = false
                cleared.manualRecoveryInProgress = false
            }
            if inputs.maintenanceMode {
                cleared.uninstallVerifiedTarget = pendingTarget
            }
            cleared.ownershipSyncPending = false
            cleared.lastError = nil
            return finalize(current: currentState, next: cleared, actions: actions, now: now, isRebootRecovery: ownedBootMismatch)
        }

        // 1b. Pending config reset independent of ownership (P1-R2-01, P1-R3-06).
        if next.pendingConfigReset {
            if next.pendingIntentUncommitted {
                var committed = next
                committed.pendingIntentUncommitted = false
                committed.updatedAt = now
                actions.append(.persistState(committed))
            }
            actions.append(.resetConfigToDisabled)
            var cleared = next
            cleared.pendingConfigReset = false
            cleared.pendingEmergencySleep = false
            cleared.pendingIntentUncommitted = false
            cleared.emergencySleepCompletedInProcess = false
            if cleared.manualRecoveryInProgress {
                cleared.recoveryRequired = false
                cleared.manualRecoveryInProgress = false
            }
            cleared.lastError = nil
            return finalize(current: currentState, next: cleared, actions: actions, now: now)
        }

        // 1c. Recovery-required mode (P0-02): refuse new holds, never adopt existing 1.
        if next.recoveryRequired {
            return ReconcileResult(nextState: currentState, actions: [])
        }

        // 1d. Maintenance / uninstall mode (P0-06, P1-R3-09, P1-R4-08): release if owned and require fresh verification.
        if inputs.maintenanceMode {
            if next.ownedByHodor {
                let restoreTarget = next.originalDisableSleep ?? false
                var pending = next
                pending.pendingRestoreTarget = restoreTarget
                pending.pendingConfigReset = inputs.config.enabled
                pending.pendingEmergencySleep = false
                pending.pendingIntentUncommitted = false
                pending.updatedAt = now
                actions.append(.persistState(pending))
                actions.append(.setSleepDisabled(restoreTarget))
                if inputs.config.enabled {
                    actions.append(.resetConfigToDisabled)
                }
                next.ownedByHodor = false
                next.originalDisableSleep = nil
                next.bootID = nil
                next.pendingRestoreTarget = nil
                next.pendingConfigReset = false
                next.pendingEmergencySleep = false
                next.emergencySleepCompletedInProcess = false
                next.uninstallVerifiedTarget = restoreTarget
                next.lastError = nil
            } else {
                if inputs.config.enabled {
                    var pending = next
                    pending.pendingConfigReset = true
                    pending.pendingIntentUncommitted = false
                    pending.updatedAt = now
                    actions.append(.persistState(pending))
                    actions.append(.resetConfigToDisabled)
                    next.pendingConfigReset = false
                }
                if let actual = inputs.sleepDisabledActual {
                    if actual == false {
                        next.uninstallVerifiedTarget = false
                        next.lastError = nil
                    } else if next.uninstallVerifiedTarget == true {
                        // Already verified original=1 from an earlier prepareUninstall AND current readback still confirms 1.
                        next.lastError = nil
                    } else {
                        // Current unowned value is 1 without a prior verified original=1 handoff: reject and clear stale evidence (P1-R4-08).
                        next.uninstallVerifiedTarget = nil
                        next.lastError = "SleepDisabled is 1 without Hodor ownership record; run `sudo hodor restore` first"
                    }
                } else {
                    next.lastError = "Cannot verify current SleepDisabled during uninstall preparation"
                    return finalize(current: currentState, next: next, actions: actions, now: now, readbackUnavailable: true)
                }
            }
            return finalize(current: currentState, next: next, actions: actions, now: now)
        }

        // 2. Reboot / stale-session recovery (P0-01).
        if rebootDetected {
            if next.ownedByHodor {
                let restoreTarget = next.originalDisableSleep ?? false
                var pending = next
                pending.pendingRestoreTarget = restoreTarget
                pending.pendingConfigReset = inputs.config.enabled
                pending.pendingEmergencySleep = false
                pending.pendingIntentUncommitted = false
                pending.updatedAt = now
                actions.append(.persistState(pending))
                actions.append(.setSleepDisabled(restoreTarget))
            } else if inputs.config.enabled {
                var pending = next
                pending.pendingConfigReset = true
                pending.pendingIntentUncommitted = false
                pending.updatedAt = now
                actions.append(.persistState(pending))
            }
            if inputs.config.enabled {
                actions.append(.resetConfigToDisabled)
            }
            next.ownedByHodor = false
            next.originalDisableSleep = nil
            next.bootID = nil
            if clearSafetyLatchesForReboot {
                next.lowBatteryLatched = false
                next.thermalLatched = false
            }
            next.pendingRestoreTarget = nil
            next.pendingConfigReset = false
            next.pendingEmergencySleep = false
            next.emergencySleepCompletedInProcess = false
            next.ownershipSyncPending = false
            next.uninstallVerifiedTarget = nil
            next.lastError = nil
            return finalize(current: currentState, next: next, actions: actions, now: now, isRebootRecovery: ownedBootMismatch)
        }

        let effectiveDesiredEnabled = inputs.config.enabled
            && !deadlineExpired
            && !unpluggedAutoOff
            && !next.lowBatteryLatched
            && !next.thermalLatched
            && !powerTelemetryUnsafe

        // 4. Enable path.
        if effectiveDesiredEnabled {
            next.uninstallVerifiedTarget = nil
            next.manualRecoveryInProgress = false
            next.emergencySleepCompletedInProcess = false
            var readbackUnavailable = false
            if !next.ownedByHodor {
                guard let currentActual = inputs.sleepDisabledActual else {
                    next.lastError = "Cannot read current SleepDisabled; refusing to enable"
                    return finalize(current: currentState, next: next, actions: actions, now: now, readbackUnavailable: true)
                }
                next.ownedByHodor = true
                next.originalDisableSleep = currentActual
                next.bootID = currentBootID
                next.pendingRestoreTarget = nil
                next.pendingConfigReset = false
                next.pendingEmergencySleep = false
                next.ownershipSyncPending = false
                next.lastError = nil
                next.updatedAt = now
                actions.append(.persistState(next))
                if currentActual == false {
                    actions.append(.setSleepDisabled(true))
                }
            } else {
                // P1-02: If previous ownership commit suffered a post-commit fsync/backup failure,
                // complete durable persistence BEFORE re-issuing SleepDisabled=1.
                if next.ownershipSyncPending {
                    next.ownershipSyncPending = false
                    next.lastError = nil
                    next.updatedAt = now
                    actions.append(.persistState(next))
                }
                if inputs.sleepDisabledActual == nil {
                    next.lastError = "Unable to verify current SleepDisabled state"
                    readbackUnavailable = true
                } else if inputs.sleepDisabledActual == false {
                    actions.append(.setSleepDisabled(true))
                    next.lastError = nil
                } else {
                    next.lastError = nil
                }
            }

            if inputs.lidChanged && inputs.lid == .closed && inputs.display == .noExternal {
                actions.append(.displaySleepNow)
            }

            return finalize(current: currentState, next: next, actions: actions, now: now, readbackUnavailable: readbackUnavailable)
        }

        // 5. Disable / Release path.
        let wasOwned = next.ownedByHodor
        let shouldResetConfig = deadlineExpired || unpluggedAutoOff

        let restoreTarget = next.originalDisableSleep ?? false
        // Only trigger emergency sleep on a live Hodor-managed safety release (never on manual off/expiry, P1-R3-01).
        let shouldEmergencySleep = wasOwned
            && inputs.config.enabled
            && !shouldResetConfig
            && !next.emergencySleepCompletedInProcess
            && (justLowBattLatched || justThermalLatched)
            && inputs.lid == .closed
            && restoreTarget == false

        if wasOwned {
            var pending = next
            pending.pendingRestoreTarget = restoreTarget
            pending.pendingConfigReset = shouldResetConfig
            pending.pendingEmergencySleep = shouldEmergencySleep
            pending.pendingIntentUncommitted = false
            pending.updatedAt = now
            actions.append(.persistState(pending))
            actions.append(.setSleepDisabled(restoreTarget))
        } else if shouldResetConfig {
            var pending = next
            pending.pendingConfigReset = true
            pending.pendingIntentUncommitted = false
            pending.updatedAt = now
            actions.append(.persistState(pending))
        }

        if shouldResetConfig {
            actions.append(.resetConfigToDisabled)
        }

        let retryEmergencySleepValid = next.pendingEmergencySleep
            && inputs.config.enabled
            && !shouldResetConfig
            && !next.emergencySleepCompletedInProcess
            && inputs.lid == .closed
            && inputs.sleepDisabledActual == false
            && (next.lowBatteryLatched || next.thermalLatched)

        if shouldEmergencySleep || retryEmergencySleepValid {
            actions.append(.systemSleepNow)
        }

        next.ownedByHodor = false
        next.originalDisableSleep = nil
        next.bootID = nil
        next.pendingRestoreTarget = nil
        next.pendingConfigReset = false
        next.pendingEmergencySleep = false
        next.pendingIntentUncommitted = false
        next.emergencySleepCompletedInProcess = false
        if powerTelemetryUnsafe && inputs.config.enabled && !next.lowBatteryLatched && !next.thermalLatched {
            next.lastError = "Power telemetry unavailable; holding sleep disabled is paused"
        } else {
            next.lastError = nil
        }

        return finalize(current: currentState, next: next, actions: actions, now: now)
    }

    private static func finalize(
        current: PersistedState,
        next: PersistedState,
        actions: [ReconcileAction],
        now: Date,
        isRebootRecovery: Bool = false,
        readbackUnavailable: Bool = false
    ) -> ReconcileResult {
        var finalActions = actions
        var finalNext = next

        let lastPersisted = finalActions.reversed().compactMap { action -> PersistedState? in
            if case .persistState(let s) = action { return s }
            return nil
        }.first ?? current

        if !finalNext.isSemanticallyEqual(to: lastPersisted) {
            finalNext.updatedAt = now
            finalActions.append(.persistState(finalNext))
        } else {
            finalNext.updatedAt = lastPersisted.updatedAt
        }
        return ReconcileResult(
            nextState: finalNext,
            actions: finalActions,
            isRebootRecovery: isRebootRecovery,
            readbackUnavailable: readbackUnavailable
        )
    }
}
