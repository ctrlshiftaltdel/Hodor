import AppKit
import HodorCore
import SwiftUI

public struct HodorPopoverView: View {
    @Bindable var vm: HodorViewModel

    public init(vm: HodorViewModel) {
        self.vm = vm
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection

            if let opTitle = vm.privilegedOperationTitle {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(opTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(8)
                .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
            }

            if vm.installationState == .appTranslocated {
                translocatedBanner
            } else if vm.installationState == .helperMissingInBundle {
                bannerView(
                    icon: "exclamationmark.octagon.fill",
                    color: .red,
                    text: "Bundled daemon helper is missing from Hodor.app. Re-download or rebuild the app bundle."
                )
            } else if case .identityUnverifiable(let reason) = vm.installationState {
                bannerView(
                    icon: "exclamationmark.shield.fill",
                    color: .red,
                    text: "\(reason) Re-download Hodor.app before installing."
                )
            } else if case .upgradeRequired(let installedVer, let bundledVer) = vm.installationState, vm.isConnected {
                upgradeBanner(installedVersion: installedVer, bundledVersion: bundledVer)
            } else if case .downgradeAvailable(let installedVer, let bundledVer) = vm.installationState, vm.isConnected {
                downgradeBanner(installedVersion: installedVer, bundledVersion: bundledVer)
            } else if case .reinstallRequired(let ver) = vm.installationState, vm.isConnected {
                reinstallBanner(version: ver)
            }

            if let snap = vm.snapshot, vm.isConnected {
                if snap.recoveryRequired {
                    recoveryRequiredBanner
                } else if snap.maintenanceMode {
                    bannerView(
                        icon: "wrench.and.screwdriver.fill",
                        color: .orange,
                        text: "Uninstall maintenance mode active (auto-resumes after 5m if cancelled)."
                    )
                } else if snap.pendingRestore {
                    bannerView(
                        icon: "arrow.triangle.2.circlepath",
                        color: .orange,
                        text: "Restoring macOS sleep policy automatically; retrying until confirmed."
                    )
                } else if snap.pendingConfigReset {
                    bannerView(
                        icon: "arrow.triangle.2.circlepath",
                        color: .orange,
                        text: "Completing pending configuration reset automatically."
                    )
                } else if snap.thermalLatched {
                    bannerView(
                        icon: "thermometer.high",
                        color: .red,
                        text: "Device thermal state is \(snap.thermal.rawValue). Sleep prevention released automatically."
                    )
                } else if snap.lowBatteryLatched {
                    bannerView(
                        icon: "battery.25",
                        color: .orange,
                        text: "Battery dropped to <= \(snap.lowBatteryThreshold)%. Waiting for >= \(snap.recoveryBatteryThreshold)% or AC power."
                    )
                } else if snap.sleepDisabledActual == nil {
                    bannerView(
                        icon: "exclamationmark.triangle.fill",
                        color: .orange,
                        text: "Unable to verify current macOS SleepDisabled state."
                    )
                }
                if let err = snap.lastError {
                    bannerView(icon: "exclamationmark.circle.fill", color: .red, text: err)
                }

                primaryControlSection(snap: snap)
                telemetrySection(snap: snap)
                settingsDisclosure(snap: snap)
            } else {
                disconnectedSection
            }

            if let err = vm.errorBanner {
                bannerView(icon: "xmark.octagon.fill", color: .red, text: err)
            }
            if let warn = vm.warningBanner {
                bannerView(icon: "exclamationmark.triangle.fill", color: .orange, text: warn)
            }
            if let info = vm.statusBanner {
                bannerView(icon: "checkmark.circle.fill", color: .green, text: info)
            }

            Divider()
            footerSection
        }
        .padding(14)
        .frame(width: 320)
        .fixedSize(horizontal: false, vertical: true)
        .background(PopoverWindowSizeFitter())
        .onAppear { vm.popoverOpened() }
        .onDisappear { vm.popoverClosed() }
        .confirmationDialog(
            "Downgrade Hodor Daemon?",
            isPresented: $vm.showDowngradeAlert,
            titleVisibility: .visible
        ) {
            Button("Downgrade to v\(HodorVersion.marketingVersion)…", role: .destructive) {
                vm.downgradeDaemon()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The installed daemon (v\(vm.downgradeDialogInstalledVersion)) is newer than this app (v\(HodorVersion.marketingVersion)). Continue only if you intentionally want to replace it with the older version.")
        }
        .confirmationDialog(
            "Uninstall Hodor Daemon?",
            isPresented: $vm.showUninstallAlert,
            titleVisibility: .visible
        ) {
            Button("Uninstall Daemon…", role: .destructive) {
                vm.uninstallDaemonPrivileged()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Administrator authorization will be requested. Hodor will safely restore macOS sleep, unload the LaunchDaemon, remove installed files, and disable Launch at Login.")
        }
    }

    private var headerSection: some View {
        HStack(spacing: 10) {
            Image(systemName: vm.menuBarSymbolName)
                .font(.title2)
                .foregroundStyle(statusColor)
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text("Hodor")
                        .font(.headline)
                    Text("v\(HodorVersion.marketingVersion)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text(vm.statusTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if vm.isConnected, let deadline = vm.snapshot?.deadline, vm.isHolding, vm.isPopoverVisible {
                TimelineView(.periodic(from: .now, by: 1.0)) { context in
                    let rem = max(0, deadline.timeIntervalSince(context.date))
                    Text(formatRemaining(rem))
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                }
            } else if vm.isConnected, vm.snapshot?.untilUnplug == true, vm.isHolding {
                Text("Until Unplug")
                    .font(.caption2)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.15), in: Capsule())
            }
        }
    }

    private var translocatedBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "folder.badge.questionmark")
                    .foregroundStyle(.orange)
                    .font(.caption)
                Text("Hodor is running from a temporary macOS security location. Move Hodor.app into /Applications and reopen it to install or manage the background daemon.")
                    .font(.caption2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                vm.openApplicationsFolder()
            } label: {
                Label("Open Applications Folder", systemImage: "folder")
                    .font(.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }

    private func upgradeBanner(installedVersion: String?, bundledVersion: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "arrow.up.circle.fill")
                    .foregroundStyle(.blue)
                    .font(.caption)
                let currentLabel = installedVersion.map { "v\($0)" } ?? "older build"
                Text("Background daemon update available (\(currentLabel) → v\(bundledVersion)).")
                    .font(.caption2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Upgrade Daemon…") {
                vm.upgradeDaemon()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(vm.isAnyOperationBusy)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }

    private func downgradeBanner(installedVersion: String, bundledVersion: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(.orange)
                    .font(.caption)
                Text("Installed daemon (v\(installedVersion)) is newer than this app (v\(bundledVersion)).")
                    .font(.caption2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Downgrade Daemon…") {
                vm.showDowngradeAlert = true
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(vm.isAnyOperationBusy)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }

    private func reinstallBanner(version: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .foregroundStyle(.blue)
                    .font(.caption)
                Text("Installed daemon binary differs from this app bundle (v\(version)).")
                    .font(.caption2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Sync Daemon Binary…") {
                vm.reinstallDaemon()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(vm.isAnyOperationBusy)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }

    private var recoveryRequiredBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.octagon.fill")
                    .foregroundStyle(.red)
                    .font(.caption)
                Text("Recovery state could not be verified. Restore macOS sleep settings and reset Hodor before enabling.")
                    .font(.caption2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Restore & Reset…") {
                vm.restoreAndResetPrivileged()
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.small)
            .disabled(vm.isAnyOperationBusy)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }

    private func primaryControlSection(snap: HodorStatusSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: { vm.toggleHold() }) {
                HStack {
                    Image(systemName: (vm.isHolding || snap.desiredEnabled) ? "lock.open.fill" : "lock.shield.fill")
                    Text(vm.primaryButtonTitle)
                        .fontWeight(.semibold)
                    Spacer()
                }
                .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint((vm.isHolding || snap.desiredEnabled) ? .orange : .accentColor)
            .disabled(vm.isAnyOperationBusy || snap.recoveryRequired || snap.maintenanceMode)

            HStack(spacing: 6) {
                ForEach(HoldPreset.allCases) { preset in
                    Button(preset.rawValue) {
                        vm.activatePreset(preset)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(isPresetActive(preset, snap: snap) ? .accentColor : nil)
                    .disabled(vm.isAnyOperationBusy || snap.recoveryRequired || snap.maintenanceMode)
                }
            }
        }
    }

    private func telemetrySection(snap: HodorStatusSnapshot) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
            GridRow {
                telemetryItem(label: "Lid", value: snap.lid.rawValue.capitalized)
                telemetryItem(label: "Display", value: displayLabel(snap.display))
                telemetryItem(
                    label: "Power",
                    value: snap.power.isValid
                        ? "\(snap.power.onAC ? "AC" : "Bat") \(snap.power.percent.map { "\($0)%" } ?? "?")"
                        : "Unknown"
                )
            }
            GridRow {
                telemetryItem(label: "Thermal", value: snap.thermal.rawValue.capitalized)
                telemetryItem(
                    label: "SleepDisabled",
                    value: snap.sleepDisabledActual.map { $0 ? "1 (Held)" : "0 (Normal)" } ?? "Unverified"
                )
                telemetryItem(label: "PID", value: "\(snap.daemonPID)")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    private func displayLabel(_ display: DisplayPresence) -> String {
        switch display {
        case .hasExternal: return "External"
        case .noExternal: return "Built-in"
        case .unknown: return "Unknown"
        }
    }

    private func telemetryItem(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.caption.monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func settingsDisclosure(snap: HodorStatusSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                vm.showSettings.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: vm.showSettings ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 10, alignment: .center)
                    Text("Settings & Protection")
                        .font(.caption.weight(.medium))
                    Spacer()
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if vm.showSettings {
                VStack(alignment: .leading, spacing: 8) {
                    Stepper(
                        "Low Battery Cut-off: \(vm.lowBatteryDraft)%",
                        value: Binding(
                            get: { vm.lowBatteryDraft },
                            set: { vm.updateLowBatteryDraft($0) }
                        ),
                        in: 5...50,
                        step: 1
                    )
                    .font(.caption)
                    .disabled(vm.isAnyOperationBusy || snap.maintenanceMode)

                    Stepper(
                        "Recovery Threshold: \(vm.recoveryBatteryDraft)%",
                        value: Binding(
                            get: { vm.recoveryBatteryDraft },
                            set: { vm.updateRecoveryBatteryDraft($0) }
                        ),
                        in: max(8, vm.lowBatteryDraft + 3)...80,
                        step: 1
                    )
                    .font(.caption)
                    .disabled(vm.isAnyOperationBusy || snap.maintenanceMode)

                    HStack {
                        Button("Apply Thresholds") {
                            vm.applyBatteryThresholds()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(vm.isAnyOperationBusy || snap.maintenanceMode)

                        Spacer()
                    }

                    Divider()

                    Toggle(
                        "Launch Menu Bar App at Login",
                        isOn: Binding(
                            get: { vm.launchAtLoginEnabled },
                            set: { vm.setLaunchAtLogin($0) }
                        )
                    )
                    .font(.caption)
                    .disabled(vm.isPrivilegedOperationRunning)

                    if let note = vm.launchAtLoginNote {
                        Text(note)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Divider()

                    HStack(spacing: 12) {
                        Button {
                            vm.repairDaemon()
                        } label: {
                            Label("Repair Daemon…", systemImage: "wrench.and.screwdriver")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .disabled(
                            vm.isAnyOperationBusy
                                || vm.installationState == .appTranslocated
                                || vm.installationState == .helperMissingInBundle
                                || isIdentityUnverifiable
                                || isDowngradeAvailable
                        )

                        Spacer()

                        Button(role: .destructive) {
                            vm.showUninstallAlert = true
                        } label: {
                            Label("Uninstall Daemon…", systemImage: "trash")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .disabled(vm.isAnyOperationBusy || snap.recoveryRequired)
                    }
                }
                .padding(.top, 6)
            }
        }
    }

    private var isIdentityUnverifiable: Bool {
        if case .identityUnverifiable = vm.installationState { return true }
        return false
    }

    private var isDowngradeAvailable: Bool {
        if case .downgradeAvailable = vm.installationState { return true }
        return false
    }

    private var disconnectedSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch vm.installationState {
            case .inspecting:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking background daemon status…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            case .appTranslocated, .helperMissingInBundle, .identityUnverifiable:
                EmptyView()
            case .notInstalled:
                bannerView(
                    icon: "bolt.slash.fill",
                    color: .secondary,
                    text: "The Hodor background daemon is not installed yet."
                )
                HStack(spacing: 8) {
                    Button("Install Daemon…") {
                        vm.installDaemon()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(vm.isAnyOperationBusy)

                    Button("Copy Command") {
                        vm.copyInstallCommand()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(vm.isAnyOperationBusy)
                }
            case .installedNotRunning(let incomplete):
                bannerView(
                    icon: "exclamationmark.triangle.fill",
                    color: .orange,
                    text: incomplete
                        ? "The background daemon installation is incomplete and not running."
                        : "The background daemon is installed but not currently running."
                )
                HStack(spacing: 8) {
                    Button("Repair & Start Daemon…") {
                        vm.repairDaemon()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(vm.isAnyOperationBusy)

                    Button("Reconnect") {
                        vm.refresh()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(vm.isAnyOperationBusy)
                }
            case .downgradeAvailable:
                bannerView(
                    icon: "bolt.slash.fill",
                    color: .secondary,
                    text: "Connecting to newer background daemon (com.hodor.daemon)…"
                )
                Button("Reconnect") {
                    vm.refresh()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(vm.isAnyOperationBusy)
            case .upgradeRequired, .reinstallRequired, .running:
                bannerView(
                    icon: "bolt.slash.fill",
                    color: .secondary,
                    text: "Connecting to background daemon (com.hodor.daemon)…"
                )
                HStack(spacing: 8) {
                    Button("Reconnect") {
                        vm.refresh()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(vm.isAnyOperationBusy)

                    Button("Repair Daemon…") {
                        vm.repairDaemon()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(vm.isAnyOperationBusy)
                }
            }
        }
    }

    private var footerSection: some View {
        HStack {
            Button(action: { vm.refresh() }) {
                Label("Refresh", systemImage: "arrow.clockwise")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .disabled(vm.isPrivilegedOperationRunning)

            Spacer()

            Button("Quit Menu Bar") {
                vm.quitApp()
            }
            .font(.caption)
            .buttonStyle(.borderless)
        }
    }

    private func bannerView(icon: String, color: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .font(.caption)
            Text(text)
                .font(.caption2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }

    private var statusColor: Color {
        if vm.installationState == .appTranslocated { return .orange }
        if !vm.isConnected { return .secondary }
        if vm.hasSafetyAlert { return .orange }
        return vm.isHolding ? .green : .secondary
    }

    private func isPresetActive(_ preset: HoldPreset, snap: HodorStatusSnapshot) -> Bool {
        guard snap.desiredEnabled else { return false }
        switch preset {
        case .untilUnplug:
            return snap.untilUnplug
        case .indefinite:
            return !snap.untilUnplug && snap.deadline == nil
        case .thirtyMinutes, .oneHour, .twoHours:
            return snap.deadline != nil && vm.selectedPreset == preset
        }
    }

    private func formatRemaining(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "00:00" }
        let clamped = min(seconds, DurationParser.maxSeconds)
        let total = Int(clamped.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}

/// Keeps the `MenuBarExtra(.window)` panel tightly sized to the SwiftUI content when
/// collapsible sections or banners expand and collapse (preventing leftover blank margins).
private struct PopoverWindowSizeFitter: NSViewRepresentable {
    func makeNSView(context: Context) -> SizeTrackingHostView {
        SizeTrackingHostView()
    }

    func updateNSView(_ nsView: SizeTrackingHostView, context: Context) {
        nsView.scheduleWindowFit()
    }
}

private final class SizeTrackingHostView: NSView {
    private var lastAppliedSize: NSSize = .zero

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleWindowFit()
    }

    override func layout() {
        super.layout()
        scheduleWindowFit()
    }

    func scheduleWindowFit() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            let targetSize = NSSize(
                width: ceil(self.bounds.width),
                height: ceil(self.bounds.height)
            )
            guard targetSize.width > 0, targetSize.height > 0 else { return }
            let currentContentSize = window.contentLayoutRect.size
            if abs(currentContentSize.width - targetSize.width) <= 1.0,
               abs(currentContentSize.height - targetSize.height) <= 1.0 {
                self.lastAppliedSize = targetSize
                return
            }
            if abs(self.lastAppliedSize.width - targetSize.width) <= 0.5,
               abs(self.lastAppliedSize.height - targetSize.height) <= 0.5,
               abs(currentContentSize.height - targetSize.height) <= 2.0 {
                return
            }
            self.lastAppliedSize = targetSize
            let oldFrame = window.frame
            var newFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: targetSize))
            newFrame.origin.x = oldFrame.origin.x
            newFrame.origin.y = oldFrame.maxY - newFrame.height
            window.setFrame(newFrame, display: true, animate: false)
        }
    }
}
