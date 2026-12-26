import Foundation
import HodorCore
import IOKit
import IOKit.pwr_mgt

/// Zero-polling IOKit clamshell + system power event monitor.
/// Subscribes to `IOPMrootDomain` interest notifications and `IORegisterForSystemPower`
/// (acknowledging `kIOMessageCanSystemSleep` and `kIOMessageSystemWillSleep` via `IOAllowPowerChange`).
public final class ClamshellMonitor: @unchecked Sendable {
    // IOKit IOMessage.h constants (system 0x38 / sub_iokit_common 0x00)
    private static let msgCanSystemSleep: UInt32 = 0xE000_0270
    private static let msgSystemWillSleep: UInt32 = 0xE000_0280
    private static let msgSystemHasPoweredOn: UInt32 = 0xE000_0300

    public enum Event: Sendable {
        /// Physical lid edge transition between `.open` and `.closed`.
        case lidChanged(LidState)
        /// Non-edge baseline update when lid state transitions from `.unknown` to a known value (P2-R3-01).
        case baselineUpdated(LidState)
        /// System woke from sleep; carries the freshly read lid state (including `.unknown`, P2-R3-01).
        case systemWoke(currentLid: LidState)
    }

    public typealias Callback = @Sendable (Event) -> Void

    private var interestNotifyPort: IONotificationPortRef?
    private var interestNotifier: io_object_t = 0
    private var rootDomainService: io_service_t = 0

    private var powerNotifyPort: IONotificationPortRef?
    private var powerNotifier: io_object_t = 0
    private var rootPowerConn: io_connect_t = 0

    private var lastLidState: LidState = .unknown
    private let callback: Callback

    public init(callback: @escaping Callback) {
        self.callback = callback
    }

    deinit {
        stop()
    }

    public static func readCurrentLidState() -> LidState {
        let rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard rootDomain != IO_OBJECT_NULL else { return .unknown }
        defer { IOObjectRelease(rootDomain) }
        return readLidState(from: rootDomain)
    }

    private static func readLidState(from service: io_service_t) -> LidState {
        guard let prop = IORegistryEntryCreateCFProperty(
            service,
            "AppleClamshellState" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return .unknown
        }
        guard let isClosed = prop as? Bool else { return .unknown }
        return isClosed ? .closed : .open
    }

    public func start() -> Bool {
        rootDomainService = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard rootDomainService != IO_OBJECT_NULL else {
            HodorLog.power.error("Unable to find IOPMrootDomain service")
            return false
        }

        // 1. Register general interest notification for AppleClamshellState flips.
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            HodorLog.power.error("IONotificationPortCreate failed for interest monitor")
            stop()
            return false
        }
        interestNotifyPort = port
        IONotificationPortSetDispatchQueue(port, DispatchQueue.main)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let interestCallback: IOServiceInterestCallback = { refcon, service, _, _ in
            guard let refcon else { return }
            let instance = Unmanaged<ClamshellMonitor>.fromOpaque(refcon).takeUnretainedValue()
            instance.handleInterestNotification(service: service)
        }

        let kr = IOServiceAddInterestNotification(
            port,
            rootDomainService,
            kIOGeneralInterest,
            interestCallback,
            selfPtr,
            &interestNotifier
        )
        guard kr == KERN_SUCCESS else {
            HodorLog.power.error("IOServiceAddInterestNotification failed: \(kr)")
            stop()
            return false
        }

        // Re-read baseline lid state AFTER notification registration (P1-06).
        lastLidState = Self.readLidState(from: rootDomainService)

        // 2. Register for system power notifications (sleep/wake handshake).
        let powerCallback: IOServiceInterestCallback = { refcon, _, messageType, messageArgument in
            guard let refcon else { return }
            let instance = Unmanaged<ClamshellMonitor>.fromOpaque(refcon).takeUnretainedValue()
            instance.handlePowerMessage(messageType: messageType, messageArgument: messageArgument)
        }

        var pPort: IONotificationPortRef?
        let conn = IORegisterForSystemPower(selfPtr, &pPort, powerCallback, &powerNotifier)
        if conn != 0, let pPort {
            rootPowerConn = conn
            powerNotifyPort = pPort
            IONotificationPortSetDispatchQueue(pPort, DispatchQueue.main)
        } else {
            HodorLog.power.warning("IORegisterForSystemPower returned 0; continuing with interest monitor only")
        }

        return true
    }

    public func stop() {
        if interestNotifier != 0 {
            IOObjectRelease(interestNotifier)
            interestNotifier = 0
        }
        if rootDomainService != 0 {
            IOObjectRelease(rootDomainService)
            rootDomainService = 0
        }
        if let port = interestNotifyPort {
            IONotificationPortDestroy(port)
            interestNotifyPort = nil
        }
        if powerNotifier != 0 {
            IODeregisterForSystemPower(&powerNotifier)
            powerNotifier = 0
        }
        if rootPowerConn != 0 {
            IOServiceClose(rootPowerConn)
            rootPowerConn = 0
        }
        if let pPort = powerNotifyPort {
            IONotificationPortDestroy(pPort)
            powerNotifyPort = nil
        }
    }

    private func handleInterestNotification(service: io_service_t) {
        let current = Self.readLidState(from: service)
        guard current != .unknown, current != lastLidState else { return }
        let previous = lastLidState
        lastLidState = current
        // Propagate .unknown -> known as a non-edge baseline update so DaemonRunner stays in sync (P2-R3-01).
        guard previous != .unknown else {
            HodorLog.power.notice("Established initial lid baseline: \(current.rawValue, privacy: .public)")
            callback(.baselineUpdated(current))
            return
        }
        HodorLog.power.notice("Lid state changed: \(previous.rawValue, privacy: .public) -> \(current.rawValue, privacy: .public)")
        callback(.lidChanged(current))
    }

    private func handlePowerMessage(messageType: UInt32, messageArgument: UnsafeMutableRawPointer?) {
        switch messageType {
        case Self.msgCanSystemSleep, Self.msgSystemWillSleep:
            if rootPowerConn != 0 {
                let arg = Int(bitPattern: messageArgument)
                IOAllowPowerChange(rootPowerConn, arg)
            }
        case Self.msgSystemHasPoweredOn:
            // Propagate fresh wake lid state unconditionally (including `.unknown`, P2-R3-01).
            let current = rootDomainService != 0 ? Self.readLidState(from: rootDomainService) : Self.readCurrentLidState()
            lastLidState = current
            callback(.systemWoke(currentLid: current))
        default:
            break
        }
    }
}
