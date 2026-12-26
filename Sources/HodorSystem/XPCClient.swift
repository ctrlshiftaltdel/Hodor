import Foundation
import HodorCore

public enum XPCClientError: Error, CustomStringConvertible {
    case connectionFailed(String)
    case timedOut
    case decodeFailed

    public var description: String {
        switch self {
        case .connectionFailed(let msg): return "XPC connection failed: \(msg)"
        case .timedOut: return "XPC request timed out"
        case .decodeFailed: return "Failed to decode status snapshot"
        }
    }
}

/// Lightweight synchronous XPC client for CLI (`hodor`) calls to the privileged daemon.
public final class XPCClient: @unchecked Sendable {
    private let machServiceName: String
    private let timeoutSeconds: TimeInterval

    /// 10s default timeout accommodates worst-case daemon pmset + readback + disk sync transaction (P1-R3-13).
    public init(
        machServiceName: String = HodorConstants.machServiceName,
        timeoutSeconds: TimeInterval = 10.0
    ) {
        self.machServiceName = machServiceName
        self.timeoutSeconds = timeoutSeconds
    }

    public func setEnabled(_ enabled: Bool, durationSeconds: Double = 0, untilUnplug: Bool = false) throws -> (Bool, String?) {
        let conn = makeConnection()
        defer { conn.invalidate() }

        let sem = DispatchSemaphore(value: 0)
        let box = ResultBox<(Bool, String?)>()

        let proxy = conn.remoteObjectProxyWithErrorHandler { error in
            box.error = XPCClientError.connectionFailed(error.localizedDescription)
            sem.signal()
        } as? HodorDaemonXPCProtocol

        guard let proxy else {
            throw XPCClientError.connectionFailed("Invalid XPC proxy")
        }

        proxy.setEnabled(enabled, durationSeconds: durationSeconds, untilUnplug: untilUnplug) { ok, errMsg in
            box.value = (ok, errMsg)
            sem.signal()
        }

        guard sem.wait(timeout: .now() + timeoutSeconds) == .success else {
            throw XPCClientError.timedOut
        }
        if let error = box.error { throw error }
        return box.value ?? (false, "Empty XPC reply")
    }

    public func getStatus() throws -> HodorStatusSnapshot {
        let conn = makeConnection()
        defer { conn.invalidate() }

        let sem = DispatchSemaphore(value: 0)
        let box = ResultBox<Data?>()

        let proxy = conn.remoteObjectProxyWithErrorHandler { error in
            box.error = XPCClientError.connectionFailed(error.localizedDescription)
            sem.signal()
        } as? HodorDaemonXPCProtocol

        guard let proxy else {
            throw XPCClientError.connectionFailed("Invalid XPC proxy")
        }

        proxy.getStatus { data in
            box.value = data
            sem.signal()
        }

        guard sem.wait(timeout: .now() + timeoutSeconds) == .success else {
            throw XPCClientError.timedOut
        }
        if let error = box.error { throw error }
        guard let optData = box.value, let data = optData else {
            throw XPCClientError.decodeFailed
        }

        let decoder = HodorJSONCoding.makeDecoder()
        guard let snapshot = try? decoder.decode(HodorStatusSnapshot.self, from: data) else {
            throw XPCClientError.decodeFailed
        }
        return snapshot
    }

    public func setBatteryThresholds(low: Int, recovery: Int) throws -> (Bool, String?) {
        let conn = makeConnection()
        defer { conn.invalidate() }

        let sem = DispatchSemaphore(value: 0)
        let box = ResultBox<(Bool, String?)>()

        let proxy = conn.remoteObjectProxyWithErrorHandler { error in
            box.error = XPCClientError.connectionFailed(error.localizedDescription)
            sem.signal()
        } as? HodorDaemonXPCProtocol

        guard let proxy else {
            throw XPCClientError.connectionFailed("Invalid XPC proxy")
        }

        proxy.setBatteryThresholds(low: low, recovery: recovery) { ok, errMsg in
            box.value = (ok, errMsg)
            sem.signal()
        }

        guard sem.wait(timeout: .now() + timeoutSeconds) == .success else {
            throw XPCClientError.timedOut
        }
        if let error = box.error { throw error }
        return box.value ?? (false, "Empty XPC reply")
    }

    public func restoreAndReset() throws -> (Bool, String?) {
        let conn = makeConnection()
        defer { conn.invalidate() }

        let sem = DispatchSemaphore(value: 0)
        let box = ResultBox<(Bool, String?)>()

        let proxy = conn.remoteObjectProxyWithErrorHandler { error in
            box.error = XPCClientError.connectionFailed(error.localizedDescription)
            sem.signal()
        } as? HodorDaemonXPCProtocol

        guard let proxy else {
            throw XPCClientError.connectionFailed("Invalid XPC proxy")
        }

        proxy.restoreAndReset { ok, errMsg in
            box.value = (ok, errMsg)
            sem.signal()
        }

        guard sem.wait(timeout: .now() + timeoutSeconds) == .success else {
            throw XPCClientError.timedOut
        }
        if let error = box.error { throw error }
        return box.value ?? (false, "Empty XPC reply")
    }

    public func prepareUninstall() throws -> (Bool, String?) {
        let conn = makeConnection()
        defer { conn.invalidate() }

        let sem = DispatchSemaphore(value: 0)
        let box = ResultBox<(Bool, String?)>()

        let proxy = conn.remoteObjectProxyWithErrorHandler { error in
            box.error = XPCClientError.connectionFailed(error.localizedDescription)
            sem.signal()
        } as? HodorDaemonXPCProtocol

        guard let proxy else {
            throw XPCClientError.connectionFailed("Invalid XPC proxy")
        }

        proxy.prepareUninstall { ok, errMsg in
            box.value = (ok, errMsg)
            sem.signal()
        }

        guard sem.wait(timeout: .now() + timeoutSeconds) == .success else {
            throw XPCClientError.timedOut
        }
        if let error = box.error { throw error }
        return box.value ?? (false, "Empty XPC reply")
    }

    private func makeConnection() -> NSXPCConnection {
        let conn = NSXPCConnection(machServiceName: machServiceName, options: .privileged)
        conn.remoteObjectInterface = HodorXPCInterface.daemonInterface()
        conn.resume()
        return conn
    }
}

private final class ResultBox<T>: @unchecked Sendable {
    var value: T?
    var error: Error?
}
