import AppKit
import Foundation
import ServiceManagement
import Testing
@testable import HodorApp
@testable import HodorCore
@testable import HodorSystem

@Suite("HodorApp ViewModel & UI v1.0.5 Tests")
@MainActor
struct HodorViewModelTests {
    private static func makeSnapshot(
        desiredEnabled: Bool = false,
        ownedByHodor: Bool = false,
        sleepDisabledActual: Bool? = false,
        originalDisableSleep: Bool? = nil,
        lowBatteryLatched: Bool = false,
        thermalLatched: Bool = false,
        recoveryRequired: Bool = false,
        pendingRestore: Bool = false,
        pendingConfigReset: Bool = false,
        pendingEmergencySleep: Bool = false,
        maintenanceMode: Bool = false,
        deadline: Date? = nil,
        untilUnplug: Bool = false
    ) -> HodorStatusSnapshot {
        HodorStatusSnapshot(
            daemonPID: 1001,
            daemonVersion: HodorVersion.marketingVersion,
            daemonBuild: HodorVersion.buildNumber,
            daemonBinarySHA256: String(repeating: "a", count: 64),
            desiredEnabled: desiredEnabled,
            ownedByHodor: ownedByHodor,
            sleepDisabledActual: sleepDisabledActual,
            originalDisableSleep: originalDisableSleep,
            lid: .open,
            power: PowerSnapshot(onAC: true, percent: 90),
            display: .noExternal,
            thermal: .nominal,
            lowBatteryLatched: lowBatteryLatched,
            thermalLatched: thermalLatched,
            recoveryRequired: recoveryRequired,
            pendingRestore: pendingRestore,
            pendingConfigReset: pendingConfigReset,
            pendingEmergencySleep: pendingEmergencySleep,
            maintenanceMode: maintenanceMode,
            lowBatteryThreshold: 15,
            recoveryBatteryThreshold: 20,
            deadline: deadline,
            untilUnplug: untilUnplug,
            lastError: nil
        )
    }

    @Test("UI-01 & UI-05: Active holding statusTitle and primaryButtonTitle copy")
    func testActiveHoldingCopyAndButtonTitles() {
        let vm = HodorViewModel(startObserver: false)

        // Standby state
        let standby = Self.makeSnapshot(desiredEnabled: false, ownedByHodor: false, sleepDisabledActual: false)
        vm.applyStateForTesting(isConnected: true, snapshot: standby)
        #expect(vm.isHolding == false)
        #expect(vm.statusTitle == "Standby (Normal Sleep)")
        #expect(vm.primaryButtonTitle == "Keep Awake")

        // Active holding state
        let holding = Self.makeSnapshot(desiredEnabled: true, ownedByHodor: true, sleepDisabledActual: true)
        vm.applyStateForTesting(isConnected: true, snapshot: holding)
        #expect(vm.isHolding == true)
        #expect(vm.statusTitle == "Keep the MacBook Awake")
        #expect(vm.primaryButtonTitle == "Allow Sleep")

        // Suspended by safety while desiredEnabled
        let suspended = Self.makeSnapshot(
            desiredEnabled: true,
            ownedByHodor: false,
            sleepDisabledActual: false,
            lowBatteryLatched: true
        )
        vm.applyStateForTesting(isConnected: true, snapshot: suspended)
        #expect(vm.isHolding == false)
        #expect(vm.isSuspendedBySafety == true)
        #expect(vm.primaryButtonTitle == "Allow Sleep")
    }

    @Test("UI-02: Preset active highlight logic matches Indefinite, timed presets, and Until Unplug")
    func testPresetActiveHighlightLogic() {
        // When desiredEnabled == false, no preset is active.
        let offSnap = Self.makeSnapshot(desiredEnabled: false, untilUnplug: false)
        for preset in HoldPreset.allCases {
            #expect(HodorViewModel.isPresetActive(preset, snap: offSnap, selectedPreset: preset) == false)
        }

        // Indefinite active
        let indefiniteSnap = Self.makeSnapshot(desiredEnabled: true, ownedByHodor: true, sleepDisabledActual: true)
        #expect(HodorViewModel.isPresetActive(.indefinite, snap: indefiniteSnap, selectedPreset: .oneHour) == true)
        #expect(HodorViewModel.isPresetActive(.oneHour, snap: indefiniteSnap, selectedPreset: .oneHour) == false)
        #expect(HodorViewModel.isPresetActive(.untilUnplug, snap: indefiniteSnap, selectedPreset: .untilUnplug) == false)

        // Until Unplug active
        let unplugSnap = Self.makeSnapshot(desiredEnabled: true, ownedByHodor: true, sleepDisabledActual: true, untilUnplug: true)
        #expect(HodorViewModel.isPresetActive(.untilUnplug, snap: unplugSnap, selectedPreset: .indefinite) == true)
        #expect(HodorViewModel.isPresetActive(.indefinite, snap: unplugSnap, selectedPreset: .indefinite) == false)

        // Timed preset (30m / 1h / 2h) active
        let timedSnap = Self.makeSnapshot(
            desiredEnabled: true,
            ownedByHodor: true,
            sleepDisabledActual: true,
            deadline: Date().addingTimeInterval(3600)
        )
        #expect(HodorViewModel.isPresetActive(.oneHour, snap: timedSnap, selectedPreset: .oneHour) == true)
        #expect(HodorViewModel.isPresetActive(.thirtyMinutes, snap: timedSnap, selectedPreset: .oneHour) == false)
        #expect(HodorViewModel.isPresetActive(.twoHours, snap: timedSnap, selectedPreset: .oneHour) == false)
        #expect(HodorViewModel.isPresetActive(.indefinite, snap: timedSnap, selectedPreset: .oneHour) == false)
        #expect(HodorViewModel.isPresetActive(.untilUnplug, snap: timedSnap, selectedPreset: .oneHour) == false)
    }

    @Test("UI-04: launchAtLoginState omits /Applications hint for .notFound and preserves .requiresApproval")
    func testLaunchAtLoginNoteForNotFound() {
        let notFound = HodorViewModel.launchAtLoginState(for: .notFound)
        #expect(notFound.enabled == false)
        #expect(notFound.note == nil)

        let requiresApproval = HodorViewModel.launchAtLoginState(for: .requiresApproval)
        #expect(requiresApproval.enabled == false)
        #expect(requiresApproval.note == "Requires approval in System Settings > Login Items.")

        let enabled = HodorViewModel.launchAtLoginState(for: .enabled)
        #expect(enabled.enabled == true)
        #expect(enabled.note == nil)
    }

    @Test("P1-13: .restore timeout convergence enforces fresh sequence, generation, clean flags, and expectedTarget")
    func testRestoreTimeoutSnapshotConvergence() {
        let cleanFalse = Self.makeSnapshot(desiredEnabled: false, ownedByHodor: false, sleepDisabledActual: false)
        let cleanTrue = Self.makeSnapshot(desiredEnabled: false, ownedByHodor: false, sleepDisabledActual: true)

        // Valid convergence with matching expectedTarget
        #expect(
            HodorViewModel.doesRestoreTimeoutSnapshotConverge(
                snap: cleanFalse,
                expectedTarget: false,
                snapshotSequence: 5,
                minSnapshotSequence: 4,
                snapshotGeneration: 3,
                minObserverGeneration: 3
            ) == true
        )

        // Valid convergence when expectedTarget is nil (any non-nil actual)
        #expect(
            HodorViewModel.doesRestoreTimeoutSnapshotConverge(
                snap: cleanTrue,
                expectedTarget: nil,
                snapshotSequence: 5,
                minSnapshotSequence: 4,
                snapshotGeneration: 3,
                minObserverGeneration: 3
            ) == true
        )

        // Rejects stale sequence
        #expect(
            HodorViewModel.doesRestoreTimeoutSnapshotConverge(
                snap: cleanFalse,
                expectedTarget: false,
                snapshotSequence: 4,
                minSnapshotSequence: 4,
                snapshotGeneration: 3,
                minObserverGeneration: 3
            ) == false
        )

        // Rejects stale generation
        #expect(
            HodorViewModel.doesRestoreTimeoutSnapshotConverge(
                snap: cleanFalse,
                expectedTarget: false,
                snapshotSequence: 5,
                minSnapshotSequence: 4,
                snapshotGeneration: 2,
                minObserverGeneration: 3
            ) == false
        )

        // Rejects mismatched expectedTarget
        #expect(
            HodorViewModel.doesRestoreTimeoutSnapshotConverge(
                snap: cleanTrue,
                expectedTarget: false,
                snapshotSequence: 5,
                minSnapshotSequence: 4,
                snapshotGeneration: 3,
                minObserverGeneration: 3
            ) == false
        )

        // Rejects nil sleepDisabledActual
        let nilActual = Self.makeSnapshot(desiredEnabled: false, ownedByHodor: false, sleepDisabledActual: nil)
        #expect(
            HodorViewModel.doesRestoreTimeoutSnapshotConverge(
                snap: nilActual,
                expectedTarget: nil,
                snapshotSequence: 5,
                minSnapshotSequence: 4,
                snapshotGeneration: 3,
                minObserverGeneration: 3
            ) == false
        )

        // Rejects recoveryRequired / pendingRestore / desiredEnabled
        let recoverySnap = Self.makeSnapshot(desiredEnabled: false, ownedByHodor: false, sleepDisabledActual: false, recoveryRequired: true)
        #expect(
            HodorViewModel.doesRestoreTimeoutSnapshotConverge(
                snap: recoverySnap,
                expectedTarget: false,
                snapshotSequence: 5,
                minSnapshotSequence: 4,
                snapshotGeneration: 3,
                minObserverGeneration: 3
            ) == false
        )
    }

    @Test("P1-13: setEnabled and applyBatteryThresholds with nil observer do not leave isBusy stuck true")
    func testNilObserverNeverSticksIsBusy() {
        let vm = HodorViewModel(startObserver: false)
        vm.setEnabled(true, preset: .indefinite)
        #expect(vm.isBusy == false)

        vm.applyBatteryThresholds()
        #expect(vm.isBusy == false)
    }

    @Test("MenuBarDoorIcon: maps all connection/hold/alert states to template 20x20 pt icons")
    func testMenuBarDoorIconStates() {
        let vm = HodorViewModel(startObserver: false)

        // Disconnected
        vm.applyStateForTesting(isConnected: false, snapshot: nil)
        #expect(vm.menuBarIconState == .disconnected)

        // Standby (disabled -> closed door)
        let standby = Self.makeSnapshot(desiredEnabled: false, ownedByHodor: false, sleepDisabledActual: false)
        vm.applyStateForTesting(isConnected: true, snapshot: standby)
        #expect(vm.menuBarIconState == .disabled)

        // Active (holding -> ajar door)
        let holding = Self.makeSnapshot(desiredEnabled: true, ownedByHodor: true, sleepDisabledActual: true)
        vm.applyStateForTesting(isConnected: true, snapshot: holding)
        #expect(vm.menuBarIconState == .active)

        // Safety alert
        let alertSnap = Self.makeSnapshot(desiredEnabled: true, ownedByHodor: false, sleepDisabledActual: false, lowBatteryLatched: true)
        vm.applyStateForTesting(isConnected: true, snapshot: alertSnap)
        #expect(vm.menuBarIconState == .alert)

        // All rendered template images share exact 20x20 pt logical size and isTemplate = true
        for state in MenuBarDoorIconState.allCases {
            let img = MenuBarDoorIcon.image(for: state)
            #expect(img.isTemplate == true)
            #expect(img.size == NSSize(width: 20, height: 20))
        }
    }
}
