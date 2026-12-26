import CoreFoundation
import Foundation
import HodorCore
import IOKit.ps

/// Zero-polling IOPS power source & battery level monitor.
public final class PowerSourceMonitor: @unchecked Sendable {
    public typealias Callback = @Sendable (PowerSnapshot) -> Void

    private var runLoopSource: CFRunLoopSource?
    private let callback: Callback

    public init(callback: @escaping Callback) {
        self.callback = callback
    }

    deinit {
        stop()
    }

    public static func readCurrentSnapshot() -> PowerSnapshot {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return PowerSnapshot(onAC: false, percent: nil, isValid: false)
        }
        guard let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef],
              !sources.isEmpty else {
            // No power sources reported -> telemetry invalid/uncertain (P1-01).
            return PowerSnapshot(onAC: false, percent: nil, isValid: false)
        }

        // Get Rule: IOPSGetProvidingPowerSourceType returns an unretained CFString (P2-01).
        let providingType = IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() as String?
        let providingOnAC: Bool?
        if providingType == (kIOPSACPowerValue as String) {
            providingOnAC = true
        } else if providingType == (kIOPSBatteryPowerValue as String) {
            providingOnAC = false
        } else {
            providingOnAC = nil
        }

        // Explicitly select the present internal battery (P1-01) so attached UPS/accessories
        // cannot spoof or overwrite MacBook battery telemetry.
        var internalBatteryDesc: [String: Any]?
        for src in sources {
            guard let desc = IOPSGetPowerSourceDescription(blob, src)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            let type = desc[kIOPSTypeKey as String] as? String
            let isPresent = desc[kIOPSIsPresentKey as String] as? Bool ?? false
            if type == (kIOPSInternalBatteryType as String) && isPresent {
                internalBatteryDesc = desc
                break
            }
        }

        guard let batteryDesc = internalBatteryDesc else {
            // No present internal battery reported -> cannot validate MacBook battery telemetry.
            return PowerSnapshot(onAC: false, percent: nil, isValid: false)
        }

        let descState = batteryDesc[kIOPSPowerSourceStateKey as String] as? String
        let descOnAC: Bool?
        if descState == (kIOPSACPowerValue as String) {
            descOnAC = true
        } else if descState == (kIOPSBatteryPowerValue as String) {
            descOnAC = false
        } else {
            descOnAC = nil
        }

        // Cross-check providingType vs internal battery state; reject contradictory telemetry (P1-01).
        if let p = providingOnAC, let d = descOnAC, p != d {
            return PowerSnapshot(onAC: false, percent: nil, isValid: false)
        }
        guard let onAC = descOnAC ?? providingOnAC else {
            return PowerSnapshot(onAC: false, percent: nil, isValid: false)
        }

        // Strict capacity bounds check: 0 <= current <= maxCap && maxCap > 0 (P1-01).
        guard let current = batteryDesc[kIOPSCurrentCapacityKey as String] as? Int,
              let maxCap = batteryDesc[kIOPSMaxCapacityKey as String] as? Int,
              maxCap > 0,
              current >= 0,
              current <= maxCap else {
            return PowerSnapshot(onAC: onAC, percent: nil, isValid: false)
        }

        let pct = Int((Double(current) / Double(maxCap) * 100.0).rounded())
        return PowerSnapshot(onAC: onAC, percent: max(0, min(100, pct)), isValid: true)
    }

    public func start() -> Bool {
        let context = Unmanaged.passUnretained(self).toOpaque()
        let cCallback: IOPowerSourceCallbackType = { ctx in
            guard let ctx else { return }
            let instance = Unmanaged<PowerSourceMonitor>.fromOpaque(ctx).takeUnretainedValue()
            instance.callback(PowerSourceMonitor.readCurrentSnapshot())
        }

        guard let source = IOPSNotificationCreateRunLoopSource(cCallback, context)?.takeRetainedValue() else {
            HodorLog.power.error("Failed to create IOPSNotificationCreateRunLoopSource")
            return false
        }
        self.runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        return true
    }

    public func stop() {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
            CFRunLoopSourceInvalidate(source)
            runLoopSource = nil
        }
    }
}
