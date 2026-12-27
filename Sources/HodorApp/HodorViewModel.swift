import AppKit
import Foundation
import HodorCore
import HodorSystem
import Observation
import ServiceManagement

public enum HoldPreset: String, CaseIterable, Identifiable, Sendable {
    case indefinite = "Indefinite"
    case thirtyMinutes = "30m"
    case oneHour = "1h"
    case twoHours = "2h"
    case untilUnplug = "Until Unplug"

    public var id: String { rawValue }

    public var durationSeconds: Double {
        switch self {
        case .thirtyMinutes: return 30 * 60
        case .oneHour: return 60 * 60
        case .twoHours: return 2 * 60 * 60
        case .indefinite, .untilUnplug: return 0
        }
    }

    public var untilUnplug: Bool {
        self == .untilUnplug
    }
}

private struct PendingConvergenceState {
    let expectedSHA: String
    let previousPID: Int32?
    let minSnapshotSequence: UInt64
    let minObserverGeneration: UInt64
    let successMessage: String
}

private enum PendingTimeoutOperation {
    case install(expectedSHA: String, previousPID: Int32?, minObserverGeneration: UInt64, successMessage: String)
    case uninstall
    case restore(expectedTarget: Bool?, minSnapshotSequence: UInt64, minObserverGeneration: UInt64)
}

@MainActor
@Observable
public final class HodorViewModel {
    public private(set) var snapshot: HodorStatusSnapshot?
    public private(set) var isConnected: Bool = false
    public private(set) var isBusy: Bool = false
    public private(set) var installationState: DaemonInstallationState
    public private(set) var privilegedOperationTitle: String?
    public private(set) var statusBanner: String?
    public private(set) var warningBanner: String?
    public private(set) var errorBanner: String?
    public var selectedPreset: HoldPreset = .indefinite
    public var lowBatteryDraft: Int = 15
    public var recoveryBatteryDraft: Int = 20
    public var thresholdsDirty: Bool = false
    public private(set) var draftRevision: Int = 0
    public var showSettings: Bool = false
    public var showUninstallAlert: Bool = false
    public var showDowngradeAlert: Bool = false
    public var isPopoverVisible: Bool = false
    public private(set) var launchAtLoginEnabled: Bool = false
    public private(set) var launchAtLoginNote: String?

    private var observer: XPCObserverClient?
    private var privilegedTask: Task<Void, Never>?
    private var installationCheckTask: Task<Void, Never>?
    private var timeoutReconciliationTask: Task<Void, Never>?
    private var cachedBundledHelperHash: CachedBundledHelperHash?
    private var cachedInstalledBinaryHash: CachedBundledHelperHash?
    private var isCheckingInstallation: Bool = false
    private var needsInstallationRecheck: Bool = false
    private var activeRequestID: UInt64 = 0
    private var snapshotSequence: UInt64 = 0
    private var latestSnapshotGeneration: UInt64 = 0
    private var lastKnownInstalledVersion: String?
    private var lastKnownInstalledBuild: String?
    private var pendingConvergence: PendingConvergenceState?
    private var pendingTimeoutOperation: PendingTimeoutOperation?

    public init(startObserver: Bool = true) {
        // Synchronously determine translocation before any user action can consume the bundle path (P2-08).
        self.installationState = DaemonInstallationInspector.isAppTranslocated()
            ? .appTranslocated
            : .inspecting

        guard startObserver else { return }

        refreshLaunchAtLoginState()
        refreshInstallationState()
        let client = XPCObserverClient(
            onStatusWithGeneration: { [weak self] snap, gen in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.applySnapshot(snap, generation: gen)
                    }
                }
            },
            onConnectionState: { [weak self] connected in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        // P1-12: Discard stale connection-state notifications superseded by a newer transition.
                        guard let liveConnected = self.observer?.currentConnectionState().isConnected,
                              liveConnected == connected else {
                            return
                        }
                        self.isConnected = connected
                        if !connected {
                            // Clear stale snapshot on disconnect so popover never shows stale hold countdowns (P2-R3-04).
                            self.snapshot = nil
                        }
                        self.refreshInstallationState()
                    }
                }
            }
        )
        self.observer = client
        client.start()
    }

    public var isPrivilegedOperationRunning: Bool {
        privilegedOperationTitle != nil
    }

    public var isAnyOperationBusy: Bool {
        isBusy || isPrivilegedOperationRunning
    }

    /// True ONLY when connected AND daemon owns the hold AND kernel `SleepDisabled` is verified `1` (P1-11, P2-R3-04).
    public var isHolding: Bool {
        guard isConnected, let snap = snapshot else { return false }
        return snap.desiredEnabled
            && snap.ownedByHodor
            && snap.sleepDisabledActual == true
            && !snap.lowBatteryLatched
            && !snap.thermalLatched
            && !snap.recoveryRequired
            && !snap.pendingRestore
            && !snap.pendingConfigReset
            && !snap.maintenanceMode
    }

    public var isSuspendedBySafety: Bool {
        guard isConnected, let snap = snapshot else { return false }
        return snap.desiredEnabled && (snap.lowBatteryLatched || snap.thermalLatched)
    }

    public var hasSafetyAlert: Bool {
        guard isConnected, let snap = snapshot else { return false }
        return snap.lowBatteryLatched
            || snap.thermalLatched
            || snap.recoveryRequired
            || snap.pendingRestore
            || snap.pendingConfigReset
            || snap.pendingEmergencySleep
            || snap.sleepDisabledActual == nil
            || snap.lastError != nil
    }

    public var menuBarIconState: MenuBarDoorIconState {
        if !isConnected {
            return .disconnected
        }
        if hasSafetyAlert {
            return .alert
        }
        return isHolding ? .active : .disabled
    }

    public var menuBarSymbolName: String {
        if !isConnected {
            return "bolt.slash"
        }
        if hasSafetyAlert {
            return "exclamationmark.triangle.fill"
        }
        return isHolding ? "door.left.hand.closed" : "door.left.hand.open"
    }

    public var statusTitle: String {
        if let opTitle = privilegedOperationTitle {
            return opTitle
        }
        if installationState == .appTranslocated {
            return "Move Hodor.app to Applications"
        }
        if !isConnected {
            switch installationState {
            case .inspecting:
                return "Checking Daemon Status…"
            case .notInstalled:
                return "Daemon Not Installed"
            case .installedNotRunning:
                return "Daemon Stopped"
            case .helperMissingInBundle:
                return "App Bundle Incomplete"
            case .identityUnverifiable:
                return "Helper Verification Failed"
            default:
                return "Daemon Disconnected"
            }
        }
        guard let snap = snapshot else { return "Connecting..." }
        if snap.recoveryRequired { return "Recovery Required" }
        if snap.maintenanceMode { return "Uninstall Prepared" }
        if snap.pendingRestore { return "Restoring Sleep Policy..." }
        if snap.pendingConfigReset { return "Resetting Hold Config..." }
        if snap.pendingEmergencySleep { return "Applying Emergency Sleep..." }
        if snap.thermalLatched { return "Thermal Protection Active" }
        if snap.lowBatteryLatched { return "Low-Battery Protection Active" }
        if isHolding { return "Keep the MacBook Awake" }
        if snap.desiredEnabled { return "Hold Pending / Unverified" }
        if snap.sleepDisabledActual == nil { return "Sleep State Unverified" }
        if snap.sleepDisabledActual == true { return "External SleepDisabled=1" }
        return "Standby (Normal Sleep)"
    }

    public var primaryButtonTitle: String {
        if isHolding || isSuspendedBySafety || snapshot?.desiredEnabled == true {
            return "Allow Sleep"
        }
        return "Keep Awake"
    }

    /// Evaluates whether a duration preset button should be prominently highlighted (UI-02).
    public func isPresetActive(_ preset: HoldPreset, snap: HodorStatusSnapshot) -> Bool {
        Self.isPresetActive(preset, snap: snap, selectedPreset: selectedPreset)
    }

    public nonisolated static func isPresetActive(
        _ preset: HoldPreset,
        snap: HodorStatusSnapshot,
        selectedPreset: HoldPreset
    ) -> Bool {
        guard snap.desiredEnabled else { return false }
        switch preset {
        case .untilUnplug:
            return snap.untilUnplug
        case .indefinite:
            return !snap.untilUnplug && snap.deadline == nil
        case .thirtyMinutes, .oneHour, .twoHours:
            return snap.deadline != nil && selectedPreset == preset
        }
    }

    /// Evaluates whether a snapshot strictly satisfies `.restore` timeout convergence (P1-13).
    public nonisolated static func doesRestoreTimeoutSnapshotConverge(
        snap: HodorStatusSnapshot,
        expectedTarget: Bool?,
        snapshotSequence: UInt64,
        minSnapshotSequence: UInt64,
        snapshotGeneration: UInt64,
        minObserverGeneration: UInt64
    ) -> Bool {
        guard snapshotSequence > minSnapshotSequence,
              snapshotGeneration >= minObserverGeneration,
              !snap.desiredEnabled,
              !snap.ownedByHodor,
              !snap.recoveryRequired,
              !snap.pendingRestore,
              !snap.pendingConfigReset,
              !snap.pendingEmergencySleep,
              let actual = snap.sleepDisabledActual else {
            return false
        }
        if let expectedTarget {
            return actual == expectedTarget
        }
        return true
    }

    public func popoverOpened() {
        isPopoverVisible = true
        refreshLaunchAtLoginState()
        refreshInstallationState()
    }

    public func popoverClosed() {
        isPopoverVisible = false
    }

    public func openApplicationsFolder() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications", isDirectory: true))
    }

    public func updateLowBatteryDraft(_ newValue: Int) {
        lowBatteryDraft = newValue
        if recoveryBatteryDraft < newValue + 3 {
            recoveryBatteryDraft = min(80, newValue + 3)
        }
        thresholdsDirty = true
        draftRevision &+= 1
    }

    public func updateRecoveryBatteryDraft(_ newValue: Int) {
        recoveryBatteryDraft = newValue
        thresholdsDirty = true
        draftRevision &+= 1
    }

    public func toggleHold() {
        if isHolding || snapshot?.desiredEnabled == true {
            setEnabled(false, preset: .indefinite)
        } else {
            setEnabled(true, preset: selectedPreset)
        }
    }

    public func activatePreset(_ preset: HoldPreset) {
        // P2-R4-04: Do not commit `selectedPreset` until daemon confirms activation.
        setEnabled(true, preset: preset)
    }

    public func setEnabled(_ enabled: Bool, preset: HoldPreset) {
        // P1-13: Guard against concurrent operations and nil observer to prevent stuck `isBusy`.
        guard !isAnyOperationBusy, let observer else { return }
        activeRequestID &+= 1
        let requestID = activeRequestID

        isBusy = true
        errorBanner = nil
        warningBanner = nil
        statusBanner = nil
        observer.setEnabled(
            enabled,
            durationSeconds: enabled ? preset.durationSeconds : 0,
            untilUnplug: enabled ? preset.untilUnplug : false
        ) { [weak self] ok, errMsg in
            Task { @MainActor [weak self] in
                guard let self, self.activeRequestID == requestID else { return }
                self.isBusy = false
                if !ok {
                    self.errorBanner = errMsg ?? "Operation failed"
                } else {
                    if enabled {
                        self.selectedPreset = preset
                    }
                    self.observer?.refreshStatus()
                }
            }
        }
    }

    public func refresh() {
        errorBanner = nil
        observer?.refreshStatus()
        refreshLaunchAtLoginState()
        refreshInstallationState()
    }

    public func applyBatteryThresholds() {
        // P1-13: Guard against concurrent operations and nil observer to prevent stuck `isBusy`.
        guard !isAnyOperationBusy, let observer else { return }
        activeRequestID &+= 1
        let requestID = activeRequestID

        let clampedLow = max(5, min(50, lowBatteryDraft))
        let clampedRecovery = max(clampedLow + 3, min(80, recoveryBatteryDraft))
        lowBatteryDraft = clampedLow
        recoveryBatteryDraft = clampedRecovery
        let submittedRevision = draftRevision

        isBusy = true
        errorBanner = nil
        warningBanner = nil
        statusBanner = nil
        observer.setBatteryThresholds(low: clampedLow, recovery: clampedRecovery) { [weak self] ok, errMsg in
            Task { @MainActor [weak self] in
                guard let self, self.activeRequestID == requestID else { return }
                self.isBusy = false
                if ok {
                    if self.draftRevision == submittedRevision {
                        self.thresholdsDirty = false
                    }
                    self.statusBanner = "Saved thresholds (<= \(clampedLow)% / recover >= \(clampedRecovery)%)"
                    self.observer?.refreshStatus()
                } else {
                    self.errorBanner = errMsg ?? "Failed to update thresholds"
                }
            }
        }
    }

    // MARK: - In-App Privileged Daemon Lifecycle

    public func installDaemon() {
        runPrivilegedInstall(
            title: "Installing Daemon…",
            successMessage: "Daemon installed and running (v\(HodorVersion.marketingVersion))."
        )
    }

    public func upgradeDaemon() {
        runPrivilegedInstall(
            title: "Upgrading Daemon…",
            successMessage: "Daemon upgraded to v\(HodorVersion.marketingVersion)."
        )
    }

    public func downgradeDaemon() {
        runPrivilegedInstall(
            title: "Downgrading Daemon…",
            successMessage: "Daemon downgraded to v\(HodorVersion.marketingVersion)."
        )
    }

    public func reinstallDaemon() {
        runPrivilegedInstall(
            title: "Reinstalling Daemon…",
            successMessage: "Daemon reinstalled and verified (v\(HodorVersion.marketingVersion))."
        )
    }

    /// True if the live or last-observed installed daemon version is newer than this app bundle.
    public var isKnownDowngrade: Bool {
        if case .downgradeAvailable = installationState {
            return true
        }
        guard let knownVer = lastKnownInstalledVersion, !knownVer.isEmpty else {
            return false
        }
        return HodorVersion.compare(
            version: knownVer,
            build: lastKnownInstalledBuild,
            toVersion: HodorVersion.marketingVersion,
            build: HodorVersion.buildNumber
        ) == .orderedDescending
    }

    public var downgradeDialogInstalledVersion: String {
        if case .downgradeAvailable(let installedVer, _) = installationState {
            return installedVer
        }
        return lastKnownInstalledVersion ?? "newer"
    }

    public func repairDaemon() {
        if isKnownDowngrade {
            showDowngradeAlert = true
            return
        }
        runPrivilegedInstall(
            title: "Repairing Daemon…",
            successMessage: "Daemon repaired and running (v\(HodorVersion.marketingVersion))."
        )
    }

    public func restoreAndResetPrivileged() {
        guard !isPrivilegedOperationRunning else { return }

        let expectedRestoreTarget = snapshot?.originalDisableSleep
        let preRestoreSeq = snapshotSequence

        // P1-11: Set busy guard first and move blocking code-signature verification off @MainActor.
        privilegedOperationTitle = "Restoring Sleep Policy…"
        errorBanner = nil
        warningBanner = nil
        statusBanner = nil
        clearPendingReconciliation()

        privilegedTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.privilegedOperationTitle = nil
                self.privilegedTask = nil
            }

            let resolved = await Task.detached(priority: .userInitiated) {
                Self.resolveVerifiedHelperForMaintenance()
            }.value

            guard let (helperURL, expectedSHA) = resolved else {
                self.errorBanner = "Unable to locate a signature-verified Hodor helper binary."
                return
            }

            let outcome = await Task.detached(priority: .userInitiated) {
                PrivilegedHelperRunner.run(
                    helperURL: helperURL,
                    subcommand: .restore,
                    expectedSHA256: expectedSHA
                )
            }.value

            switch outcome {
            case .succeeded:
                self.statusBanner = "Sleep policy restored and Hodor reset."
                self.observer?.reconnectNow()
                self.refreshInstallationState()
            case .cancelled:
                break
            case .authorizationDenied:
                self.errorBanner = "Administrator authorization was denied."
            case .timedOut:
                // P1-13: Require a post-reconnect fresh-generation snapshot matching full restore criteria.
                let minGen = (self.observer?.currentGeneration() ?? 0) &+ 1
                self.handleIndeterminateTimeout(
                    action: "Restore",
                    pendingOp: .restore(
                        expectedTarget: expectedRestoreTarget,
                        minSnapshotSequence: max(preRestoreSeq, self.snapshotSequence),
                        minObserverGeneration: minGen
                    )
                )
            case .failed(_, let message):
                self.errorBanner = message
            }
        }
    }

    /// Single-transaction privileged uninstall: does NOT call XPC `prepareUninstall()` prior to
    /// administrator authorization, ensuring cancelling the password prompt has zero side effects.
    /// Retains the busy operation guard through observer reset and Login Item unregistration (P2-06).
    public func uninstallDaemonPrivileged() {
        guard !isPrivilegedOperationRunning else { return }

        // P1-11: Set busy guard first and move blocking code-signature verification off @MainActor.
        privilegedOperationTitle = "Uninstalling Daemon…"
        errorBanner = nil
        warningBanner = nil
        statusBanner = nil
        clearPendingReconciliation()

        privilegedTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.privilegedOperationTitle = nil
                self.privilegedTask = nil
            }

            let resolved = await Task.detached(priority: .userInitiated) {
                Self.resolveVerifiedHelperForMaintenance()
            }.value

            guard let (helperURL, expectedSHA) = resolved else {
                self.errorBanner = "Unable to locate a signature-verified Hodor helper binary."
                return
            }

            let outcome = await Task.detached(priority: .userInitiated) {
                PrivilegedHelperRunner.run(
                    helperURL: helperURL,
                    subcommand: .uninstall,
                    expectedSHA256: expectedSHA
                )
            }.value

            switch outcome {
            case .succeeded:
                await self.finalizeUninstallCleanup(backgroundCompleted: false)
            case .cancelled:
                break
            case .authorizationDenied:
                self.errorBanner = "Administrator authorization was denied."
            case .timedOut:
                self.handleIndeterminateTimeout(action: "Uninstall", pendingOp: .uninstall)
            case .failed(_, let message):
                self.errorBanner = message
            }
        }
    }

    private func runPrivilegedInstall(title: String, successMessage: String) {
        guard !isPrivilegedOperationRunning else { return }
        guard !DaemonInstallationInspector.isAppTranslocated() else {
            installationState = .appTranslocated
            errorBanner = "Move Hodor.app to /Applications before installing the daemon."
            return
        }

        let helperURL = DaemonInstallationInspector.bundledHelperURL()
        let previousPID = snapshot?.daemonPID

        privilegedOperationTitle = title
        errorBanner = nil
        warningBanner = nil
        statusBanner = nil
        clearPendingReconciliation()

        privilegedTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.privilegedOperationTitle = nil
                self.privilegedTask = nil
            }

            // Fail closed: require valid bundle code signature, signature-bound sealed SHA-256,
            // AND matching on-disk helper digest before requesting administrator privileges (P0-01).
            let verification = await Task.detached(priority: .userInitiated) { () -> (sha: String?, error: String?) in
                do {
                    _ = try PrivilegedHelperRunner.validateHelperPath(helperURL.path)
                } catch {
                    return (nil, error.localizedDescription)
                }
                let (sigValid, sealedSHA) = DaemonInstallationInspector.verifyBundleSignatureAndSealedHelperSHA256()
                guard sigValid else {
                    return (nil, "App bundle code signature verification failed; refusing privileged execution.")
                }
                guard let sealedSHA else {
                    return (nil, "App bundle is missing sealed daemon helper digest metadata; re-download Hodor.app.")
                }
                guard let computedSHA = BinaryIdentity.sha256Hex(atPath: helperURL.path),
                      computedSHA == sealedSHA else {
                    return (nil, "Bundled daemon helper failed integrity verification against sealed app metadata.")
                }
                return (sealedSHA, nil)
            }.value

            guard let expectedSHA = verification.sha else {
                self.errorBanner = verification.error ?? "Unable to verify bundled daemon helper."
                self.refreshInstallationState()
                return
            }

            let outcome = await Task.detached(priority: .userInitiated) {
                PrivilegedHelperRunner.run(
                    helperURL: helperURL,
                    subcommand: .install,
                    expectedSHA256: expectedSHA
                )
            }.value

            switch outcome {
            case .cancelled:
                return
            case .authorizationDenied:
                self.errorBanner = "Administrator authorization was denied."
                return
            case .timedOut:
                let minGen = (self.observer?.currentGeneration() ?? 0) &+ 1
                self.handleIndeterminateTimeout(
                    action: "Daemon installation",
                    pendingOp: .install(
                        expectedSHA: expectedSHA,
                        previousPID: previousPID,
                        minObserverGeneration: minGen,
                        successMessage: successMessage
                    )
                )
                return
            case .failed(_, let message):
                self.errorBanner = message
                self.refreshInstallationState()
                return
            case .succeeded:
                break
            }

            // Require a fresh-generation snapshot after reconnect within a 5s monotonic deadline (P2-07).
            let preReconnectSeq = self.snapshotSequence
            self.observer?.reconnectNow()
            let postReconnectGen = self.observer?.currentGeneration() ?? 0

            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(5)
            var converged = false
            while clock.now < deadline {
                if self.isConnected,
                   self.snapshotSequence > preReconnectSeq,
                   self.latestSnapshotGeneration >= postReconnectGen,
                   let snap = self.snapshot {
                    let pidOK = (previousPID == nil) || (snap.daemonPID != previousPID)
                    let hashOK = (snap.daemonBinarySHA256 == expectedSHA)
                    let versionOK = snap.daemonVersion == HodorVersion.marketingVersion
                        && snap.daemonBuild == HodorVersion.buildNumber
                    if pidOK && hashOK && versionOK {
                        converged = true
                        break
                    }
                }
                try? await Task.sleep(for: .milliseconds(150))
            }

            self.refreshInstallationState()

            if converged {
                self.statusBanner = successMessage
            } else {
                // Retain full freshness requirements (previousPID + sequence + snapshot generation) for deferred convergence.
                self.pendingConvergence = PendingConvergenceState(
                    expectedSHA: expectedSHA,
                    previousPID: previousPID,
                    minSnapshotSequence: preReconnectSeq,
                    minObserverGeneration: postReconnectGen,
                    successMessage: successMessage
                )
                self.warningBanner = "Daemon installed; waiting for verified XPC connection…"
                self.observer?.refreshStatus()
            }
        }
    }

    private func handleIndeterminateTimeout(action: String, pendingOp: PendingTimeoutOperation) {
        pendingTimeoutOperation = pendingOp
        warningBanner = "\(action) timed out and may still be finishing in the background. Reconciling daemon status…"
        observer?.reconnectNow()
        refreshInstallationState()
        startTimeoutReconciliationLoop()
    }

    private func startTimeoutReconciliationLoop() {
        timeoutReconciliationTask?.cancel()
        timeoutReconciliationTask = Task { @MainActor [weak self] in
            for _ in 0..<30 {
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled, let self, let pending = self.pendingTimeoutOperation else {
                    return
                }
                switch pending {
                case .install, .restore:
                    self.observer?.refreshStatus()
                case .uninstall:
                    break
                }
                self.refreshInstallationState()
            }
            guard !Task.isCancelled, let self else { return }
            // P1-13: Clear finished task handle and surface terminal unconfirmed timeout warning.
            self.timeoutReconciliationTask = nil
            if self.pendingTimeoutOperation != nil {
                self.warningBanner = "Timed-out operation could not be confirmed automatically. Click Refresh to check current daemon status."
            }
        }
    }

    private func finalizeUninstallCleanup(backgroundCompleted: Bool) async {
        self.observer?.disconnectAndReset()
        self.isConnected = false
        self.snapshot = nil
        self.lastKnownInstalledVersion = nil
        self.lastKnownInstalledBuild = nil
        self.installationState = .notInstalled

        let hadLoginItem = (SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval)
        var loginItemError: String?
        if hadLoginItem {
            do {
                try await SMAppService.mainApp.unregister()
            } catch {
                loginItemError = error.localizedDescription
            }
        }
        self.refreshLaunchAtLoginState()
        self.refreshInstallationState()

        let baseMsg = backgroundCompleted
            ? "Daemon uninstall completed in background and macOS sleep verified"
            : "Daemon uninstalled and macOS sleep verified"
        if let loginErr = loginItemError {
            self.warningBanner = "\(baseMsg), but removing Launch at Login failed: \(loginErr)"
        } else {
            self.warningBanner = nil
            self.statusBanner = "\(baseMsg)."
        }
    }

    private func clearPendingReconciliation() {
        pendingConvergence = nil
        pendingTimeoutOperation = nil
        timeoutReconciliationTask?.cancel()
        timeoutReconciliationTask = nil
    }

    /// Resolves a cryptographically verified bundled helper ONLY (strict bundle signature + sealed SHA-256).
    private nonisolated static func resolveVerifiedBundledHelper() -> (URL, String)? {
        let bundled = DaemonInstallationInspector.bundledHelperURL()
        guard !DaemonInstallationInspector.isAppTranslocated(),
              (try? PrivilegedHelperRunner.validateHelperPath(bundled.path)) != nil else {
            return nil
        }
        let (sigValid, sealedSHA) = DaemonInstallationInspector.verifyBundleSignatureAndSealedHelperSHA256()
        guard sigValid, let sealedSHA,
              BinaryIdentity.sha256Hex(atPath: bundled.path) == sealedSHA else {
            return nil
        }
        return (bundled, sealedSHA)
    }

    /// Resolves a cryptographically verified helper for maintenance (`restore`/`uninstall`).
    /// Never trusts an unsigned/unsealed bundled helper or a non-root/writable installed helper (P0-01).
    private nonisolated static func resolveVerifiedHelperForMaintenance() -> (URL, String)? {
        if let bundled = resolveVerifiedBundledHelper() {
            return bundled
        }
        if let verifiedInstalledSHA = DaemonInstallationInspector.validateInstalledHelper(atPath: HodorConstants.binaryInstallPath) {
            return (URL(fileURLWithPath: HodorConstants.binaryInstallPath), verifiedInstalledSHA)
        }
        return nil
    }

    /// Copies a self-verifying, root-staged install command that enforces the exact same SHA-256
    /// staging trust boundary as in-app privileged execution (P0-01, P1-11, P2-08).
    public func copyInstallCommand() {
        guard !isAnyOperationBusy else { return }
        if DaemonInstallationInspector.isAppTranslocated() {
            installationState = .appTranslocated
            errorBanner = "Move Hodor.app to /Applications before copying or running the install command."
            return
        }

        isBusy = true
        errorBanner = nil
        warningBanner = nil
        statusBanner = nil

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isBusy = false }

            let cmd = await Task.detached(priority: .userInitiated) { () -> String? in
                guard let (verifiedURL, verifiedSHA) = Self.resolveVerifiedBundledHelper() else {
                    return nil
                }
                return try? PrivilegedHelperRunner.stagedShellCommand(
                    helperPath: verifiedURL.path,
                    subcommand: .install,
                    expectedSHA256: verifiedSHA
                )
            }.value

            guard let cmd else {
                self.errorBanner = "Cannot copy install command: bundled helper failed signature/integrity verification."
                self.refreshInstallationState()
                return
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(cmd, forType: .string)
            self.statusBanner = "Verified install command copied to clipboard."
        }
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        guard !isPrivilegedOperationRunning else { return }
        errorBanner = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshLaunchAtLoginState()
        } catch {
            refreshLaunchAtLoginState()
            errorBanner = "Launch at Login failed: \(error.localizedDescription)"
        }
    }

    public func quitApp() {
        observer?.stop()
        NSApplication.shared.terminate(nil)
    }

    /// Single-flight coalesced installation state inspection caching both bundled and installed helper hashes (P1-12).
    public func refreshInstallationState() {
        if isCheckingInstallation {
            needsInstallationRecheck = true
            return
        }
        isCheckingInstallation = true

        installationCheckTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isCheckingInstallation = false
                self.installationCheckTask = nil
            }

            repeat {
                self.needsInstallationRecheck = false
                let bundleURL = Bundle.main.bundleURL
                let connected = self.isConnected
                let snap = self.snapshot
                let cachedBundled = self.cachedBundledHelperHash
                let cachedInstalled = self.cachedInstalledBinaryHash

                let result = await Task.detached(priority: .utility) { () -> (
                    state: DaemonInstallationState,
                    updatedBundled: CachedBundledHelperHash?,
                    updatedInstalled: CachedBundledHelperHash?
                ) in
                    let collected = DaemonInstallationInspector.collectFacts(
                        bundleURL: bundleURL,
                        isXPCConnected: connected,
                        snapshot: snap,
                        cachedBundledHelperHash: cachedBundled,
                        cachedInstalledBinaryHash: cachedInstalled
                    )
                    return (
                        DaemonInstallationEvaluator.evaluate(collected.facts),
                        collected.updatedCache,
                        collected.updatedInstalledCache
                    )
                }.value

                self.cachedBundledHelperHash = result.updatedBundled
                self.cachedInstalledBinaryHash = result.updatedInstalled
                self.installationState = result.state

                // P1-12: Launch background uninstall finalization in a dedicated `privilegedTask`
                // guarded by `privilegedOperationTitle` rather than inside `installationCheckTask`.
                if case .uninstall = self.pendingTimeoutOperation,
                   !self.isConnected,
                   result.state == .notInstalled,
                   !self.isPrivilegedOperationRunning {
                    self.pendingTimeoutOperation = nil
                    self.timeoutReconciliationTask?.cancel()
                    self.timeoutReconciliationTask = nil
                    self.privilegedOperationTitle = "Finalizing Uninstall…"
                    self.privilegedTask = Task { @MainActor [weak self] in
                        guard let self else { return }
                        defer {
                            self.privilegedOperationTitle = nil
                            self.privilegedTask = nil
                        }
                        await self.finalizeUninstallCleanup(backgroundCompleted: true)
                    }
                }
            } while self.needsInstallationRecheck
        }
    }

    public nonisolated static func launchAtLoginState(for status: SMAppService.Status) -> (enabled: Bool, note: String?) {
        switch status {
        case .enabled:
            return (true, nil)
        case .requiresApproval:
            return (false, "Requires approval in System Settings > Login Items.")
        case .notFound:
            // UI-04: Do not display the /Applications install note for .notFound.
            return (false, nil)
        case .notRegistered:
            return (false, nil)
        @unknown default:
            return (false, nil)
        }
    }

    private func refreshLaunchAtLoginState() {
        let state = Self.launchAtLoginState(for: SMAppService.mainApp.status)
        launchAtLoginEnabled = state.enabled
        launchAtLoginNote = state.note
    }

    /// Testing helper to inject live connection state & snapshot without a live MachService.
    public func applyStateForTesting(isConnected: Bool, snapshot: HodorStatusSnapshot?) {
        self.isConnected = isConnected
        self.snapshot = snapshot
    }

    private func applySnapshot(_ snap: HodorStatusSnapshot, generation snapshotGeneration: UInt64) {
        // Reject delayed snapshots delivered after disconnect or from a superseded connection generation.
        guard let observer = self.observer else { return }
        let liveState = observer.currentConnectionState()
        guard self.isConnected,
              liveState.isConnected,
              snapshotGeneration == liveState.generation else {
            return
        }

        self.snapshot = snap
        self.snapshotSequence &+= 1
        self.latestSnapshotGeneration = snapshotGeneration
        if let ver = snap.daemonVersion, !ver.isEmpty {
            self.lastKnownInstalledVersion = ver
            self.lastKnownInstalledBuild = snap.daemonBuild
        }
        if !thresholdsDirty {
            self.lowBatteryDraft = max(5, min(50, snap.lowBatteryThreshold))
            self.recoveryBatteryDraft = max(self.lowBatteryDraft + 3, min(80, snap.recoveryBatteryThreshold))
        }

        // Auto-resolve pending post-install convergence with originating snapshot generation freshness.
        if let pending = pendingConvergence,
           self.snapshotSequence > pending.minSnapshotSequence,
           snapshotGeneration >= pending.minObserverGeneration,
           (pending.previousPID == nil || snap.daemonPID != pending.previousPID),
           snap.daemonBinarySHA256 == pending.expectedSHA,
           snap.daemonVersion == HodorVersion.marketingVersion,
           snap.daemonBuild == HodorVersion.buildNumber {
            self.pendingConvergence = nil
            self.warningBanner = nil
            self.statusBanner = pending.successMessage
        }

        // Auto-resolve pending timed-out install or restore once live daemon confirms completion.
        if let pendingTimeout = pendingTimeoutOperation {
            switch pendingTimeout {
            case .install(let expectedSHA, let previousPID, let minGen, let successMsg):
                if snapshotGeneration >= minGen,
                   (previousPID == nil || snap.daemonPID != previousPID),
                   snap.daemonBinarySHA256 == expectedSHA,
                   snap.daemonVersion == HodorVersion.marketingVersion,
                   snap.daemonBuild == HodorVersion.buildNumber {
                    self.pendingTimeoutOperation = nil
                    self.timeoutReconciliationTask?.cancel()
                    self.timeoutReconciliationTask = nil
                    self.warningBanner = nil
                    self.statusBanner = successMsg
                }
            case .restore(let expectedTarget, let minSeq, let minGen):
                if Self.doesRestoreTimeoutSnapshotConverge(
                    snap: snap,
                    expectedTarget: expectedTarget,
                    snapshotSequence: self.snapshotSequence,
                    minSnapshotSequence: minSeq,
                    snapshotGeneration: snapshotGeneration,
                    minObserverGeneration: minGen
                ) {
                    self.pendingTimeoutOperation = nil
                    self.timeoutReconciliationTask?.cancel()
                    self.timeoutReconciliationTask = nil
                    self.warningBanner = nil
                    self.statusBanner = "Sleep policy restored and Hodor reset."
                }
            case .uninstall:
                break
            }
        }

        refreshInstallationState()
    }
}
