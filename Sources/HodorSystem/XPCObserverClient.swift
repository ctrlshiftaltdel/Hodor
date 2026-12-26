import Foundation
import HodorCore

/// Persistent, generation-guarded event-driven XPC client for `Hodor.app` (P1-10, P1-R3-13, P2-R3-04).
/// All connection lifecycle mutations are serialized on `stateQueue`; stale callbacks from superseded
/// connections are discarded via monotonic `generation` numbers.
public final class XPCObserverClient: @unchecked Sendable {
    private let machServiceName: String
    private let requestTimeoutSeconds: TimeInterval
    private let disableAutoConnectForTesting: Bool
    private let stateQueue = DispatchQueue(label: "com.hodor.xpc.observer.state")
    private var connection: NSXPCConnection?
    private var generation: UInt64 = 0
    private var isStarted = false
    private var isCurrentlyConnected = false
    private var reconnectDelay: TimeInterval = 1.0
    private var reconnectWorkItem: DispatchWorkItem?
    private let onStatusWithGeneration: @Sendable (HodorStatusSnapshot, UInt64) -> Void
    private let onConnectionState: @Sendable (Bool) -> Void

    public convenience init(
        machServiceName: String = HodorConstants.machServiceName,
        requestTimeoutSeconds: TimeInterval = 10.0,
        disableAutoConnectForTesting: Bool = false,
        onStatus: @escaping @Sendable (HodorStatusSnapshot) -> Void,
        onConnectionState: @escaping @Sendable (Bool) -> Void
    ) {
        self.init(
            machServiceName: machServiceName,
            requestTimeoutSeconds: requestTimeoutSeconds,
            disableAutoConnectForTesting: disableAutoConnectForTesting,
            onStatusWithGeneration: { snap, _ in onStatus(snap) },
            onConnectionState: onConnectionState
        )
    }

    public init(
        machServiceName: String = HodorConstants.machServiceName,
        requestTimeoutSeconds: TimeInterval = 10.0,
        disableAutoConnectForTesting: Bool = false,
        onStatusWithGeneration: @escaping @Sendable (HodorStatusSnapshot, UInt64) -> Void,
        onConnectionState: @escaping @Sendable (Bool) -> Void
    ) {
        self.machServiceName = machServiceName
        self.requestTimeoutSeconds = requestTimeoutSeconds
        self.disableAutoConnectForTesting = disableAutoConnectForTesting
        self.onStatusWithGeneration = onStatusWithGeneration
        self.onConnectionState = onConnectionState
    }

    public func start() {
        stateQueue.async { [weak self] in
            guard let self, !self.isStarted else { return }
            self.isStarted = true
            self.reconnectDelay = 1.0
            self.connectOnStateQueue()
        }
    }

    public func stop() {
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.isStarted = false
            self.generation &+= 1
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            let conn = self.connection
            self.connection = nil
            conn?.invalidationHandler = nil
            conn?.interruptionHandler = nil
            conn?.invalidate()
            self.updateConnectionStateOnStateQueue(false)
        }
    }

    public func refreshStatus() {
        stateQueue.async { [weak self] in
            guard let self else { return }
            if !self.isStarted {
                self.isStarted = true
                self.reconnectDelay = 1.0
                self.connectOnStateQueue()
                return
            }
            guard let conn = self.connection else {
                self.reconnectDelay = 1.0
                self.connectOnStateQueue()
                return
            }
            self.requestStatusOnStateQueue(conn: conn, gen: self.generation)
        }
    }

    /// Resets reconnect backoff, immediately publishes disconnection for any superseded connection,
    /// restarts the observer if stopped, and opens a fresh XPC connection.
    public func reconnectNow() {
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.isStarted = true
            self.reconnectDelay = 1.0
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            self.updateConnectionStateOnStateQueue(false)
            self.connectOnStateQueue()
        }
    }

    /// Stops reconnection attempts, invalidates any active connection, and resets state after uninstall.
    public func disconnectAndReset() {
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.isStarted = false
            self.generation &+= 1
            self.reconnectDelay = 1.0
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            let conn = self.connection
            self.connection = nil
            conn?.invalidationHandler = nil
            conn?.interruptionHandler = nil
            conn?.invalidate()
            self.updateConnectionStateOnStateQueue(false)
        }
    }

    public func setEnabled(
        _ enabled: Bool,
        durationSeconds: Double = 0,
        untilUnplug: Bool = false,
        completion: @escaping @Sendable (Bool, String?) -> Void
    ) {
        performMutatingCall(completion: completion) { proxy, done in
            proxy.setEnabled(enabled, durationSeconds: durationSeconds, untilUnplug: untilUnplug) { ok, err in
                done(ok, err)
            }
        }
    }

    public func setBatteryThresholds(
        low: Int,
        recovery: Int,
        completion: @escaping @Sendable (Bool, String?) -> Void
    ) {
        performMutatingCall(completion: completion) { proxy, done in
            proxy.setBatteryThresholds(low: low, recovery: recovery) { ok, err in
                done(ok, err)
            }
        }
    }

    public func prepareUninstall(completion: @escaping @Sendable (Bool, String?) -> Void) {
        performMutatingCall(completion: completion) { proxy, done in
            proxy.prepareUninstall { ok, err in
                done(ok, err)
            }
        }
    }

    /// Returns the current monotonic connection generation (used to verify fresh post-reconnect convergence).
    public func currentGeneration() -> UInt64 {
        stateQueue.sync { generation }
    }

    /// Returns the authoritative live connection state and generation serialized on `stateQueue`.
    public func currentConnectionState() -> (isConnected: Bool, generation: UInt64) {
        stateQueue.sync { (isCurrentlyConnected, generation) }
    }

    /// Deterministic test inspection helpers (serialize on `stateQueue` so tests never race).
    public func debugStateSnapshot() -> (isStarted: Bool, isConnected: Bool, generation: UInt64, hasConnection: Bool) {
        stateQueue.sync {
            (isStarted, isCurrentlyConnected, generation, connection != nil)
        }
    }

    /// Injects a status payload for a specific generation (used by unit tests to verify stale-callback rejection).
    public func injectStatusPayloadForTesting(_ data: Data?, generation gen: UInt64) {
        stateQueue.sync {
            handleStatusPayloadOnStateQueue(data, forGeneration: gen)
        }
    }

    private func requestStatusOnStateQueue(conn: NSXPCConnection, gen: UInt64) {
        // Apply bounded status request timeout so hung replies trigger disconnect/reconnect (P2-R3-04).
        let timer = DispatchSource.makeTimerSource(queue: stateQueue)
        timer.schedule(deadline: .now() + requestTimeoutSeconds)
        timer.setEventHandler { [weak self] in
            timer.cancel()
            self?.handleDisconnectOnStateQueue(forGeneration: gen)
        }
        timer.resume()

        let proxy = conn.remoteObjectProxyWithErrorHandler { [weak self] _ in
            guard let self else { return }
            self.stateQueue.async { [weak self] in
                timer.cancel()
                self?.handleDisconnectOnStateQueue(forGeneration: gen)
            }
        } as? HodorDaemonXPCProtocol

        guard let proxy else {
            timer.cancel()
            handleDisconnectOnStateQueue(forGeneration: gen)
            return
        }

        proxy.getStatus { [weak self] data in
            guard let self else { return }
            self.stateQueue.async { [weak self] in
                timer.cancel()
                self?.handleStatusPayloadOnStateQueue(data, forGeneration: gen)
            }
        }
    }

    private func performMutatingCall(
        completion: @escaping @Sendable (Bool, String?) -> Void,
        invoke: @escaping @Sendable (HodorDaemonXPCProtocol, @escaping @Sendable (Bool, String?) -> Void) -> Void
    ) {
        let once = OnceCallback(completion)
        stateQueue.async { [weak self] in
            guard let self, self.isStarted, let conn = self.connection else {
                once.fire(false, "Daemon XPC connection unavailable")
                return
            }
            let gen = self.generation
            let timer = DispatchSource.makeTimerSource(queue: self.stateQueue)
            timer.schedule(deadline: .now() + self.requestTimeoutSeconds)
            timer.setEventHandler {
                timer.cancel()
                once.fire(false, "XPC request timed out")
            }
            timer.resume()

            let proxy = conn.remoteObjectProxyWithErrorHandler { [weak self] err in
                guard let self else {
                    once.fire(false, err.localizedDescription)
                    return
                }
                self.stateQueue.async { [weak self] in
                    timer.cancel()
                    if let self, self.generation == gen {
                        self.handleDisconnectOnStateQueue(forGeneration: gen)
                    }
                    once.fire(false, err.localizedDescription)
                }
            } as? HodorDaemonXPCProtocol

            guard let proxy else {
                timer.cancel()
                once.fire(false, "Invalid XPC proxy")
                return
            }

            invoke(proxy) { [weak self] ok, errMsg in
                guard let self else {
                    once.fire(false, "XPC client deallocated before reply")
                    return
                }
                self.stateQueue.async { [weak self] in
                    timer.cancel()
                    guard let self, self.isStarted, self.generation == gen else {
                        once.fire(false, "XPC connection reset before reply")
                        return
                    }
                    once.fire(ok, errMsg)
                }
            }
        }
    }

    private func connectOnStateQueue() {
        guard isStarted else { return }
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil

        generation &+= 1
        let gen = generation

        let oldConn = connection
        oldConn?.invalidationHandler = nil
        oldConn?.interruptionHandler = nil
        oldConn?.invalidate()
        connection = nil

        if disableAutoConnectForTesting {
            return
        }

        let conn = NSXPCConnection(machServiceName: machServiceName, options: .privileged)
        conn.remoteObjectInterface = HodorXPCInterface.daemonInterface()
        conn.exportedInterface = HodorXPCInterface.clientInterface()
        conn.exportedObject = ObserverExportBridge { [weak self] data in
            self?.handleStatusPayload(data, forGeneration: gen)
        }

        conn.interruptionHandler = { [weak self] in
            self?.handleDisconnect(forGeneration: gen)
        }
        conn.invalidationHandler = { [weak self] in
            self?.handleDisconnect(forGeneration: gen)
        }

        connection = conn
        conn.resume()

        if let proxy = conn.remoteObjectProxyWithErrorHandler({ [weak self] _ in
            self?.handleDisconnect(forGeneration: gen)
        }) as? HodorDaemonXPCProtocol {
            proxy.registerObserver()
            requestStatusOnStateQueue(conn: conn, gen: gen)
        }
    }

    private func handleStatusPayload(_ data: Data?, forGeneration gen: UInt64) {
        stateQueue.async { [weak self] in
            self?.handleStatusPayloadOnStateQueue(data, forGeneration: gen)
        }
    }

    private func handleStatusPayloadOnStateQueue(_ data: Data?, forGeneration gen: UInt64) {
        guard isStarted, generation == gen else { return }
        guard let data else {
            handleDisconnectOnStateQueue(forGeneration: gen)
            return
        }
        let decoder = HodorJSONCoding.makeDecoder()
        guard let snapshot = try? decoder.decode(HodorStatusSnapshot.self, from: data) else {
            handleDisconnectOnStateQueue(forGeneration: gen)
            return
        }
        reconnectDelay = 1.0
        updateConnectionStateOnStateQueue(true)
        onStatusWithGeneration(snapshot, gen)
    }

    private func handleDisconnect(forGeneration gen: UInt64) {
        stateQueue.async { [weak self] in
            self?.handleDisconnectOnStateQueue(forGeneration: gen)
        }
    }

    private func handleDisconnectOnStateQueue(forGeneration gen: UInt64) {
        guard isStarted, generation == gen else { return }
        generation &+= 1

        let oldConn = connection
        connection = nil
        oldConn?.invalidationHandler = nil
        oldConn?.interruptionHandler = nil
        oldConn?.invalidate()

        updateConnectionStateOnStateQueue(false)

        guard reconnectWorkItem == nil else { return }
        let delay = reconnectDelay
        reconnectDelay = min(reconnectDelay * 2.0, 60.0)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.reconnectWorkItem = nil
            self.connectOnStateQueue()
        }
        reconnectWorkItem = work
        stateQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func updateConnectionStateOnStateQueue(_ connected: Bool) {
        guard connected != isCurrentlyConnected else { return }
        isCurrentlyConnected = connected
        onConnectionState(connected)
    }
}

private final class OnceCallback: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private let callback: @Sendable (Bool, String?) -> Void

    init(_ callback: @escaping @Sendable (Bool, String?) -> Void) {
        self.callback = callback
    }

    func fire(_ ok: Bool, _ err: String?) {
        lock.lock()
        guard !fired else {
            lock.unlock()
            return
        }
        fired = true
        lock.unlock()
        callback(ok, err)
    }
}

private final class ObserverExportBridge: NSObject, HodorClientXPCProtocol, @unchecked Sendable {
    private let onData: @Sendable (Data) -> Void

    init(onData: @escaping @Sendable (Data) -> Void) {
        self.onData = onData
    }

    func statusDidChange(_ statusData: Data) {
        onData(statusData)
    }
}
