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

            if let snap = vm.snapshot, vm.isConnected {
                if snap.recoveryRequired {
                    bannerView(
                        icon: "exclamationmark.octagon.fill",
                        color: .red,
                        text: "Recovery state could not be verified. Run `sudo hodor restore` before enabling."
                    )
                } else if snap.maintenanceMode {
                    bannerView(
                        icon: "wrench.and.screwdriver.fill",
                        color: .orange,
                        text: "Uninstall prepared (auto-resumes after 5m if cancelled). Run the copied `sudo` command in Terminal."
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
            if let info = vm.statusBanner {
                bannerView(icon: "checkmark.circle.fill", color: .green, text: info)
            }

            Divider()
            footerSection
        }
        .padding(14)
        .frame(width: 310)
        .onAppear { vm.isPopoverVisible = true }
        .onDisappear { vm.isPopoverVisible = false }
    }

    private var headerSection: some View {
        HStack(spacing: 10) {
            Image(systemName: vm.menuBarSymbolName)
                .font(.title2)
                .foregroundStyle(statusColor)
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text("Hodor")
                    .font(.headline)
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
            .disabled(vm.isBusy || snap.recoveryRequired || snap.maintenanceMode)

            HStack(spacing: 6) {
                ForEach(HoldPreset.allCases) { preset in
                    Button(preset.rawValue) {
                        vm.activatePreset(preset)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(isPresetActive(preset, snap: snap) ? .accentColor : nil)
                    .disabled(vm.isBusy || snap.recoveryRequired || snap.maintenanceMode)
                }
            }
        }
    }

    private func telemetrySection(snap: HodorStatusSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                telemetryItem(label: "Lid", value: snap.lid.rawValue.capitalized)
                Spacer()
                telemetryItem(label: "Display", value: displayLabel(snap.display))
                Spacer()
                telemetryItem(
                    label: "Power",
                    value: snap.power.isValid
                        ? "\(snap.power.onAC ? "AC" : "Bat") \(snap.power.percent.map { "\($0)%" } ?? "?")"
                        : "Unknown"
                )
            }
            HStack {
                telemetryItem(label: "Thermal", value: snap.thermal.rawValue.capitalized)
                Spacer()
                telemetryItem(
                    label: "SleepDisabled",
                    value: snap.sleepDisabledActual.map { $0 ? "1 (Held)" : "0 (Normal)" } ?? "Unverified"
                )
                Spacer()
                telemetryItem(label: "PID", value: "\(snap.daemonPID)")
            }
        }
        .padding(8)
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
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.monospacedDigit())
        }
    }

    private func settingsDisclosure(snap: HodorStatusSnapshot) -> some View {
        DisclosureGroup("Settings & Protection", isExpanded: $vm.showSettings) {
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
                .disabled(vm.isBusy || snap.maintenanceMode)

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
                .disabled(vm.isBusy || snap.maintenanceMode)

                HStack {
                    Button("Apply Thresholds") {
                        vm.applyBatteryThresholds()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(vm.isBusy || snap.maintenanceMode)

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

                if let note = vm.launchAtLoginNote {
                    Text(note)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Divider()

                Button(role: .destructive) {
                    vm.showUninstallAlert = true
                } label: {
                    Label("Prepare Safe Uninstall", systemImage: "trash")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .disabled(vm.isBusy || snap.recoveryRequired)
                .confirmationDialog(
                    "Restore SleepDisabled and prepare uninstall?",
                    isPresented: $vm.showUninstallAlert,
                    titleVisibility: .visible
                ) {
                    Button("Restore & Copy Uninstall Command", role: .destructive) {
                        vm.prepareSafeUninstall()
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Hodor will restore macOS sleep immediately and copy the final root uninstall command to your clipboard.")
                }
            }
            .padding(.top, 6)
        }
        .font(.caption.weight(.medium))
    }

    private var disconnectedSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            bannerView(
                icon: "bolt.slash.fill",
                color: .secondary,
                text: "Background daemon (com.hodor.daemon) is not running or not installed yet."
            )
            HStack {
                Button("Reconnect") { vm.refresh() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("Copy Install Command") { vm.copyInstallCommand() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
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
