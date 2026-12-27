import Foundation
import HodorCore

public protocol XPCCommandHandling: AnyObject, Sendable {
    func handleSetEnabled(
        _ enabled: Bool,
        durationSeconds: Double,
        untilUnplug: Bool,
        completion: @escaping @Sendable (Bool, String?) -> Void
    )
    func handleGetStatusData(completion: @escaping @Sendable (Data?) -> Void)
    func handleSetBatteryThresholds(
        low: Int,
        recovery: Int,
        completion: @escaping @Sendable (Bool, String?) -> Void
    )
    func handleRestoreAndReset(completion: @escaping @Sendable (Bool, String?) -> Void)
    func handlePrepareUninstall(completion: @escaping @Sendable (Bool, String?) -> Void)
}

/// Privileged MachService XPC listener embedded in `HodorDaemon`.
///
/// Privilege Policy (P1-07):
/// - In ad-hoc signed / local CLT builds (no Developer ID Team ID), all mutating XPC calls re-verify
///   current admin-group membership (`uid == 0` or `gid 80`) via `SystemInfo.isAuthorizedAdmin(uid:)`
///   on every request (never cached across the connection lifetime).
/// - When distributed with a stable Developer ID Team ID, `requiredCodeSigningRequirement` can be set
///   to enforce `NSXPCConnection.setCodeSigningRequirement(_:)` in addition to admin UID checks.
public final class XPCServer: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    public static let defaultMaxConnections = 64

    private let listener: NSXPCListener
    private weak var handler: XPCCommandHandling?
    private let requiredCodeSigningRequirement: String?
    private let maxConnections: Int
    private let lock = NSLock()
    private var isStopped: Bool = false
    private var connections: [ObjectIdentifier: NSXPCConnection] = [:]
    private var observerIDs: Set<ObjectIdentifier> = []

    public init(
        machServiceName: String = HodorConstants.machServiceName,
        requiredCodeSigningRequirement: String? = nil,
        maxConnections: Int = XPCServer.defaultMaxConnections,
        handler: XPCCommandHandling
    ) {
        self.listener = NSXPCListener(machServiceName: machServiceName)
        self.requiredCodeSigningRequirement = requiredCodeSigningRequirement
        self.maxConnections = max(1, maxConnections)
        self.handler = handler
        super.init()
        self.listener.delegate = self
    }

    /// Anonymous-listener initializer for unit testing connection limits and shutdown behavior (P1-10).
    public init(
        anonymousListener: NSXPCListener,
        requiredCodeSigningRequirement: String? = nil,
        maxConnections: Int = XPCServer.defaultMaxConnections,
        handler: XPCCommandHandling
    ) {
        self.listener = anonymousListener
        self.requiredCodeSigningRequirement = requiredCodeSigningRequirement
        self.maxConnections = max(1, maxConnections)
        self.handler = handler
        super.init()
        self.listener.delegate = self
    }

    public func start() {
        listener.resume()
        HodorLog.xpc.notice("XPC listener resumed on \(HodorConstants.machServiceName, privacy: .public)")
    }

    public func stop() {
        lock.lock()
        isStopped = true
        let active = Array(connections.values)
        connections.removeAll()
        observerIDs.removeAll()
        lock.unlock()

        listener.invalidate()
        for conn in active {
            conn.invalidate()
        }
    }

    /// True when at least one active XPC client has registered for status broadcasts (P2-01).
    public var hasObservers: Bool {
        lock.lock()
        let result = !observerIDs.isEmpty
        lock.unlock()
        return result
    }

    public var activeConnectionCount: Int {
        lock.lock()
        let count = connections.count
        lock.unlock()
        return count
    }

    /// Broadcasts status updates ONLY to connections that explicitly called `registerObserver()` (P2-06).
    public func broadcastStatus(_ data: Data) {
        lock.lock()
        let targets = observerIDs.compactMap { connections[$0] }
        lock.unlock()
        for conn in targets {
            if let proxy = conn.remoteObjectProxyWithErrorHandler({ error in
                HodorLog.xpc.debug("Observer broadcast failed: \(error.localizedDescription, privacy: .public)")
            }) as? HodorClientXPCProtocol {
                proxy.statusDidChange(data)
            }
        }
    }

    fileprivate func markObserver(connectionID: ObjectIdentifier) {
        lock.lock()
        if !isStopped, connections[connectionID] != nil {
            observerIDs.insert(connectionID)
        }
        lock.unlock()
    }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        let connID = ObjectIdentifier(newConnection)

        if let req = requiredCodeSigningRequirement {
            newConnection.setCodeSigningRequirement(req)
        }

        let uid = newConnection.effectiveUserIdentifier
        let pid = newConnection.processIdentifier

        let bridge = XPCConnectionBridge(
            connectionID: connID,
            uid: uid,
            pid: pid,
            server: self,
            handler: handler
        )

        newConnection.exportedInterface = HodorXPCInterface.daemonInterface()
        newConnection.exportedObject = bridge
        newConnection.remoteObjectInterface = HodorXPCInterface.clientInterface()

        newConnection.invalidationHandler = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.connections.removeValue(forKey: connID)
            self.observerIDs.remove(connID)
            self.lock.unlock()
        }
        // Explicitly invalidate interrupted connections so invalidationHandler performs unified cleanup (P1-10).
        newConnection.interruptionHandler = { [weak newConnection] in
            newConnection?.invalidate()
        }

        lock.lock()
        guard !isStopped, connections.count < maxConnections else {
            let stopped = isStopped
            let count = connections.count
            lock.unlock()
            HodorLog.xpc.warning("Rejected XPC connection (stopped=\(stopped), active=\(count)/\(self.maxConnections))")
            newConnection.invalidationHandler = nil
            newConnection.interruptionHandler = nil
            newConnection.invalidate()
            return false
        }
        connections[connID] = newConnection
        lock.unlock()

        newConnection.resume()
        HodorLog.xpc.debug("Accepted XPC connection pid=\(pid) uid=\(uid)")
        return true
    }
}

private struct ReplyBox<T>: @unchecked Sendable {
    let call: T
}

private final class XPCConnectionBridge: NSObject, HodorDaemonXPCProtocol, @unchecked Sendable {
    private let connectionID: ObjectIdentifier
    private let uid: uid_t
    private let pid: pid_t
    private weak var server: XPCServer?
    private weak var handler: XPCCommandHandling?

    init(
        connectionID: ObjectIdentifier,
        uid: uid_t,
        pid: pid_t,
        server: XPCServer?,
        handler: XPCCommandHandling?
    ) {
        self.connectionID = connectionID
        self.uid = uid
        self.pid = pid
        self.server = server
        self.handler = handler
    }

    func registerObserver() {
        server?.markObserver(connectionID: connectionID)
    }

    func setEnabled(
        _ enabled: Bool,
        durationSeconds: Double,
        untilUnplug: Bool,
        withReply reply: @escaping (Bool, String?) -> Void
    ) {
        // Re-verify admin membership on every mutating call (P1-07).
        guard SystemInfo.isAuthorizedAdmin(uid: uid) else {
            HodorLog.xpc.warning("Rejected unauthorized setEnabled from uid=\(self.uid) pid=\(self.pid)")
            reply(false, "Unauthorized: admin privileges required")
            return
        }
        guard let validatedDuration = DurationParser.validateOptional(durationSeconds) else {
            reply(false, "Invalid duration: must be finite and between 1s and 7d (or 0 for indefinite)")
            return
        }
        guard let handler else {
            reply(false, "Daemon handler unavailable")
            return
        }
        let box = ReplyBox(call: reply)
        handler.handleSetEnabled(enabled, durationSeconds: validatedDuration, untilUnplug: untilUnplug) { ok, err in
            box.call(ok, err)
        }
    }

    func getStatus(withReply reply: @escaping (Data?) -> Void) {
        guard let handler else {
            reply(nil)
            return
        }
        let box = ReplyBox(call: reply)
        handler.handleGetStatusData { data in
            box.call(data)
        }
    }

    func setBatteryThresholds(
        low: Int,
        recovery: Int,
        withReply reply: @escaping (Bool, String?) -> Void
    ) {
        guard SystemInfo.isAuthorizedAdmin(uid: uid) else {
            HodorLog.xpc.warning("Rejected unauthorized setBatteryThresholds from uid=\(self.uid) pid=\(self.pid)")
            reply(false, "Unauthorized: admin privileges required")
            return
        }
        guard low >= 5, low <= 50, recovery >= low + 3, recovery <= 80 else {
            reply(false, "Invalid thresholds: low must be 5..50 and recovery >= low + 3 (max 80)")
            return
        }
        guard let handler else {
            reply(false, "Daemon handler unavailable")
            return
        }
        let box = ReplyBox(call: reply)
        handler.handleSetBatteryThresholds(low: low, recovery: recovery) { ok, err in
            box.call(ok, err)
        }
    }

    func restoreAndReset(withReply reply: @escaping (Bool, String?) -> Void) {
        guard SystemInfo.isAuthorizedAdmin(uid: uid) else {
            HodorLog.xpc.warning("Rejected unauthorized restoreAndReset from uid=\(self.uid) pid=\(self.pid)")
            reply(false, "Unauthorized: admin privileges required")
            return
        }
        guard let handler else {
            reply(false, "Daemon handler unavailable")
            return
        }
        let box = ReplyBox(call: reply)
        handler.handleRestoreAndReset { ok, err in
            box.call(ok, err)
        }
    }

    func prepareUninstall(withReply reply: @escaping (Bool, String?) -> Void) {
        guard SystemInfo.isAuthorizedAdmin(uid: uid) else {
            HodorLog.xpc.warning("Rejected unauthorized prepareUninstall from uid=\(self.uid) pid=\(self.pid)")
            reply(false, "Unauthorized: admin privileges required")
            return
        }
        guard let handler else {
            reply(false, "Daemon handler unavailable")
            return
        }
        let box = ReplyBox(call: reply)
        handler.handlePrepareUninstall { ok, err in
            box.call(ok, err)
        }
    }
}
