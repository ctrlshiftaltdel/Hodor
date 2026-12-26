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

@MainActor
@Observable
public final class HodorViewModel {
    public private(set) var snapshot: HodorStatusSnapshot?
    public private(set) var isConnected: Bool = false
    public private(set) var isBusy: Bool = false
    public private(set) var statusBanner: String?
    public private(set) var errorBanner: String?
    public var selectedPreset: HoldPreset = .indefinite
    public var lowBatteryDraft: Int = 15
    public var recoveryBatteryDraft: Int = 20
    public var thresholdsDirty: Bool = false
    public private(set) var draftRevision: Int = 0
    public var showSettings: Bool = false
    public var showUninstallAlert: Bool = false
    public var isPopoverVisible: Bool = false
    public private(set) var launchAtLoginEnabled: Bool = false
    public private(set) var launchAtLoginNote: String?

    private var observer: XPCObserverClient?

    public init() {
        refreshLaunchAtLoginState()
        let client = XPCObserverClient(
            onStatus: { [weak self] snap in
                Task { @MainActor [weak self] in
                    self?.applySnapshot(snap)
                }
            },
            onConnectionState: { [weak self] connected in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isConnected = connected
                    if !connected {
                        // Clear stale snapshot on disconnect so popover never shows stale hold countdowns (P2-R3-04).
                        self.snapshot = nil
                    }
                }
            }
        )
        self.observer = client
        client.start()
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
        if !isConnected { return "Daemon Disconnected" }
        guard let snap = snapshot else { return "Connecting..." }
        if snap.recoveryRequired { return "Recovery Required" }
        if snap.maintenanceMode { return "Uninstall Prepared" }
        if snap.pendingRestore { return "Restoring Sleep Policy..." }
        if snap.pendingConfigReset { return "Resetting Hold Config..." }
        if snap.pendingEmergencySleep { return "Applying Emergency Sleep..." }
        if snap.thermalLatched { return "Thermal Protection Active" }
        if snap.lowBatteryLatched { return "Low-Battery Protection Active" }
        if isHolding { return "Holding the Door" }
        if snap.desiredEnabled { return "Hold Pending / Unverified" }
        if snap.sleepDisabledActual == nil { return "Sleep State Unverified" }
        if snap.sleepDisabledActual == true { return "External SleepDisabled=1" }
        return "Standby (Normal Sleep)"
    }

    public var primaryButtonTitle: String {
        if isHolding {
            return "Release Door (Allow Sleep)"
        }
        if isSuspendedBySafety || snapshot?.desiredEnabled == true {
            return "Cancel Hold Session"
        }
        return "Hold the Door"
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
        isBusy = true
        errorBanner = nil
        statusBanner = nil
        observer?.setEnabled(
            enabled,
            durationSeconds: enabled ? preset.durationSeconds : 0,
            untilUnplug: enabled ? preset.untilUnplug : false
        ) { [weak self] ok, errMsg in
            Task { @MainActor [weak self] in
                guard let self else { return }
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
    }

    public func applyBatteryThresholds() {
        let clampedLow = max(5, min(50, lowBatteryDraft))
        let clampedRecovery = max(clampedLow + 3, min(80, recoveryBatteryDraft))
        lowBatteryDraft = clampedLow
        recoveryBatteryDraft = clampedRecovery
        let submittedRevision = draftRevision

        isBusy = true
        errorBanner = nil
        statusBanner = nil
        observer?.setBatteryThresholds(low: clampedLow, recovery: clampedRecovery) { [weak self] ok, errMsg in
            Task { @MainActor [weak self] in
                guard let self else { return }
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

    public func prepareSafeUninstall() {
        isBusy = true
        errorBanner = nil
        statusBanner = nil
        observer?.prepareUninstall { [weak self] ok, errMsg in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isBusy = false
                if ok {
                    let cmd = "sudo \(Self.shellQuoted(HodorConstants.binaryInstallPath)) uninstall"
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(cmd, forType: .string)
                    self.statusBanner = "SleepDisabled restored safely. Uninstall command copied to clipboard."
                    self.observer?.refreshStatus()
                } else {
                    self.errorBanner = errMsg ?? "Failed to prepare uninstall"
                }
            }
        }
    }

    /// Uses the bundled helper binary inside `Hodor.app/Contents/Helpers/com.hodor.daemon` for fresh installs (P1-12).
    public func copyInstallCommand() {
        let bundledHelper = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/com.hodor.daemon")
            .path
        let installerPath = FileManager.default.isExecutableFile(atPath: bundledHelper)
            ? bundledHelper
            : HodorConstants.binaryInstallPath
        let cmd = "sudo \(Self.shellQuoted(installerPath)) install"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        statusBanner = "Install command copied to clipboard."
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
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

    private func refreshLaunchAtLoginState() {
        switch SMAppService.mainApp.status {
        case .enabled:
            launchAtLoginEnabled = true
            launchAtLoginNote = nil
        case .requiresApproval:
            launchAtLoginEnabled = false
            launchAtLoginNote = "Requires approval in System Settings > Login Items."
        case .notFound:
            launchAtLoginEnabled = false
            launchAtLoginNote = "Install Hodor.app in /Applications to enable Launch at Login."
        case .notRegistered:
            launchAtLoginEnabled = false
            launchAtLoginNote = nil
        @unknown default:
            launchAtLoginEnabled = false
            launchAtLoginNote = nil
        }
    }

    private func applySnapshot(_ snap: HodorStatusSnapshot) {
        self.snapshot = snap
        if !thresholdsDirty {
            self.lowBatteryDraft = max(5, min(50, snap.lowBatteryThreshold))
            self.recoveryBatteryDraft = max(self.lowBatteryDraft + 3, min(80, snap.recoveryBatteryThreshold))
        }
    }

    private static func shellQuoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
