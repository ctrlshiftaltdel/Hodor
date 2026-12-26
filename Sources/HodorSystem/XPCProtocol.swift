import Foundation

@objc public protocol HodorDaemonXPCProtocol {
    /// Registers the calling connection as a live status observer (GUI menu bar app).
    /// Transient CLI connections do not call this and therefore never receive status broadcasts (P2-06).
    func registerObserver()

    /// Enable or disable Hodor.
    /// - Parameters:
    ///   - enabled: Desired state.
    ///   - durationSeconds: > 0 sets a bounded wall-clock deadline (`now + durationSeconds`); <= 0 means no timer.
    ///   - untilUnplug: If true, automatically disable when AC power is unplugged.
    func setEnabled(
        _ enabled: Bool,
        durationSeconds: Double,
        untilUnplug: Bool,
        withReply reply: @escaping (Bool, String?) -> Void
    )

    /// Returns JSON-encoded `HodorStatusSnapshot`.
    func getStatus(withReply reply: @escaping (Data?) -> Void)

    /// Updates low-battery protection thresholds.
    func setBatteryThresholds(
        low: Int,
        recovery: Int,
        withReply reply: @escaping (Bool, String?) -> Void
    )

    /// Restores SleepDisabled to original (or 0), clears any recovery-required state, and resets config to off.
    func restoreAndReset(withReply reply: @escaping (Bool, String?) -> Void)

    /// Enters maintenance mode (rejecting new mutations), restores original SleepDisabled, and verifies readback
    /// before uninstalling (P0-06).
    func prepareUninstall(withReply reply: @escaping (Bool, String?) -> Void)
}

@objc public protocol HodorClientXPCProtocol {
    /// Broadcast from daemon to registered observer clients whenever status changes.
    func statusDidChange(_ statusData: Data)
}

public enum HodorXPCInterface {
    public static func daemonInterface() -> NSXPCInterface {
        NSXPCInterface(with: HodorDaemonXPCProtocol.self)
    }

    public static func clientInterface() -> NSXPCInterface {
        NSXPCInterface(with: HodorClientXPCProtocol.self)
    }
}
