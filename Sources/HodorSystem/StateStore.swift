import Darwin
import Foundation
import HodorCore

public enum StateStoreError: Error, LocalizedError, PostCommitError {
    case insecurePath(String)
    case invalidState(String)
    case daemonLockBusy
    case lifecycleLockBusy
    case posixFailure(operation: String, code: Int32)
    /// Indicates the primary file rename already succeeded on disk, but subsequent parent-dir fsync
    /// or backup write failed; callers should treat disk state as potentially mutated (P1-R3-05, P1-R4-05).
    case postCommitSyncFailure(operation: String, code: Int32)

    public var isPostCommitFailure: Bool {
        if case .postCommitSyncFailure = self { return true }
        return false
    }

    public var errorDescription: String? {
        switch self {
        case .insecurePath(let msg):
            return "Insecure path: \(msg)"
        case .invalidState(let msg):
            return "Invalid recovery state: \(msg)"
        case .daemonLockBusy:
            return "Daemon lock is currently held by a running Hodor daemon"
        case .lifecycleLockBusy:
            return "Another Hodor install, uninstall, or restore operation is already in progress"
        case .posixFailure(let op, let code):
            return "POSIX \(op) failed: \(String(cString: strerror(code))) (errno=\(code))"
        case .postCommitSyncFailure(let op, let code):
            return "Post-commit \(op) failed after file replacement: \(String(cString: strerror(code))) (errno=\(code))"
        }
    }
}

/// Holds exclusive `flock` descriptors for both the primary `/private/var/run/hodor/daemon.lock`
/// and (during migration from legacy `d1287fb` installs) any pre-existing support-directory `daemon.lock`.
public final class DaemonLockHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var primaryFD: Int32
    private var legacyFD: Int32?

    public init(primaryFD: Int32, legacyFD: Int32? = nil) {
        self.primaryFD = primaryFD
        self.legacyFD = legacyFD
    }

    public func release() {
        lock.lock()
        let lfd = legacyFD
        let pfd = primaryFD
        legacyFD = nil
        primaryFD = -1
        lock.unlock()

        if let lfd, lfd >= 0 {
            _ = flock(lfd, LOCK_UN)
            _ = close(lfd)
        }
        if pfd >= 0 {
            _ = flock(pfd, LOCK_UN)
            _ = close(pfd)
        }
    }

    deinit {
        release()
    }
}

/// Extended storage protocol injectable into `DaemonRunner` for production and fault-injection testing.
public protocol DaemonStateStoring: StateStoring {
    func ensureDirectory() throws
    func acquireDaemonLock() throws -> Int32?
    func acquireDaemonLockLease() throws -> DaemonLockHandle?
    func loadStateResult() -> StateLoadResult
    func savePID(_ pid: pid_t) throws
}

public extension DaemonStateStoring {
    func acquireDaemonLockLease() throws -> DaemonLockHandle? {
        try acquireDaemonLock().map { DaemonLockHandle(primaryFD: $0, legacyFD: nil) }
    }
}

/// Manages durable, atomic, symlink-safe storage under `/Library/Application Support/Hodor` (P1-03, P1-08, P1-09, P1-R3-11, P2-R4-03).
public final class StateStore: DaemonStateStoring, @unchecked Sendable {
    public let directoryURL: URL
    public let lockDirectoryURL: URL
    public let configURL: URL
    public let stateURL: URL
    public let stateBackupURL: URL
    public let pidURL: URL
    public let lockURL: URL
    public let legacyLockURL: URL
    public let lifecycleLockURL: URL

    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(
        directoryPath: String = HodorConstants.defaultSupportDirectory,
        lockDirectoryPath: String? = nil
    ) {
        self.directoryURL = URL(fileURLWithPath: directoryPath, isDirectory: true)
        let resolvedLockDir: String
        if let lockDirectoryPath {
            resolvedLockDir = lockDirectoryPath
        } else if directoryPath == HodorConstants.defaultSupportDirectory {
            resolvedLockDir = HodorConstants.defaultLockDirectory
        } else {
            resolvedLockDir = directoryPath
        }
        self.lockDirectoryURL = URL(fileURLWithPath: resolvedLockDir, isDirectory: true)
        self.configURL = directoryURL.appendingPathComponent("config.json")
        self.stateURL = directoryURL.appendingPathComponent("state.json")
        self.stateBackupURL = directoryURL.appendingPathComponent("state.json.bak")
        self.pidURL = directoryURL.appendingPathComponent("daemon.pid")
        self.lockURL = lockDirectoryURL.appendingPathComponent("daemon.lock")
        self.legacyLockURL = directoryURL.appendingPathComponent("daemon.lock")
        self.lifecycleLockURL = lockDirectoryURL.appendingPathComponent("lifecycle.lock")

        self.encoder = HodorJSONCoding.makeEncoder()
        self.decoder = HodorJSONCoding.makeDecoder()
    }

    public func ensureDirectory() throws {
        _ = try ensureSecureDirectory(at: directoryURL)
    }

    /// Ensures the support directory exists and returns `true` ONLY if this call atomically created it (`mkdir` succeeded).
    @discardableResult
    public func ensureDirectoryTrackingCreation() throws -> Bool {
        try ensureSecureDirectory(at: directoryURL)
    }

    public func ensureLockDirectory() throws {
        _ = try ensureSecureDirectory(at: lockDirectoryURL)
    }

    @discardableResult
    private func ensureSecureDirectory(at targetURL: URL) throws -> Bool {
        let fm = FileManager.default
        let path = targetURL.path
        let parentURL = targetURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: parentURL.path) {
            try fm.createDirectory(at: parentURL, withIntermediateDirectories: true)
        }

        // Atomically distinguish fresh creation vs pre-existing directory without TOCTOU (P2-R4-03).
        var createdFresh = false
        if mkdir(path, 0o755) == 0 {
            createdFresh = true
        } else if errno != EEXIST {
            throw StateStoreError.posixFailure(operation: "mkdir(\(path))", code: errno)
        }

        let dirFD = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK)
        guard dirFD >= 0 else {
            if errno == ENOTDIR || errno == ELOOP {
                throw StateStoreError.insecurePath("\(path) exists and is not a real directory")
            }
            throw StateStoreError.posixFailure(operation: "open(\(path))", code: errno)
        }
        defer { _ = close(dirFD) }

        var fdStat = stat()
        guard fstat(dirFD, &fdStat) == 0 else {
            throw StateStoreError.posixFailure(operation: "fstat(\(path))", code: errno)
        }
        guard (fdStat.st_mode & S_IFMT) == S_IFDIR else {
            throw StateStoreError.insecurePath("\(path) is not a directory")
        }
        if SystemInfo.isRoot {
            if !createdFresh && fdStat.st_uid != 0 {
                throw StateStoreError.insecurePath("Pre-existing directory \(path) is not owned by root (uid=\(fdStat.st_uid))")
            }
            if createdFresh && fchown(dirFD, 0, 0) != 0 {
                throw StateStoreError.posixFailure(operation: "fchown(\(path))", code: errno)
            }
        }
        if fchmod(dirFD, 0o755) != 0 {
            throw StateStoreError.posixFailure(operation: "fchmod(\(path))", code: errno)
        }
        return createdFresh
    }

    /// Strict config loader distinguishing missing, valid, corrupt, and I/O error outcomes (P1-R4-01).
    public func loadConfigResult() -> ConfigLoadResult {
        var st = stat()
        if lstat(configURL.path, &st) != 0 {
            if errno == ENOENT { return .missing }
            return .ioError("Cannot stat config.json: \(String(cString: strerror(errno)))")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return .corrupt("config.json is not a regular file")
        }
        let data: Data
        do {
            data = try readRegularFileNoFollow(at: configURL)
        } catch let err as StateStoreError {
            if case .insecurePath(let msg) = err {
                return .corrupt(msg)
            }
            return .ioError("Cannot read config.json: \(err.localizedDescription)")
        } catch {
            return .ioError("Cannot read config.json: \(error.localizedDescription)")
        }
        do {
            let decoded = try decoder.decode(HodorConfig.self, from: data)
            return .valid(decoded)
        } catch {
            return .corrupt("Failed to decode config.json: \(error.localizedDescription)")
        }
    }

    public func loadConfig() -> HodorConfig {
        switch loadConfigResult() {
        case .valid(let cfg):
            return cfg
        case .missing, .corrupt, .ioError:
            return HodorConfig()
        }
    }

    public func saveConfig(_ config: HodorConfig) throws {
        try ensureDirectory()
        let data = try encoder.encode(config)
        try writeAtomicallyAndSync(data: data, to: configURL, mode: 0o644)
    }

    /// Strict recovery-state loader distinguishing missing, valid, corrupt, and I/O error outcomes (P0-02, P0-R2-03).
    public func loadStateResult() -> StateLoadResult {
        let primaryResult = decodeStateFile(at: stateURL)
        switch primaryResult {
        case .valid:
            return primaryResult
        case .missing:
            var bakStat = stat()
            if lstat(stateBackupURL.path, &bakStat) == 0 {
                return .corrupt("Primary state.json is missing while state.json.bak exists")
            } else if errno != ENOENT {
                return .ioError("Cannot inspect state.json.bak: \(String(cString: strerror(errno)))")
            }
            return .missing
        case .corrupt(let primaryErr), .ioError(let primaryErr):
            if case .valid(let backupState) = decodeStateFile(at: stateBackupURL) {
                HodorLog.store.warning("Primary state.json unreadable (\(primaryErr, privacy: .public)); recovered from state.json.bak")
                return .valid(backupState)
            }
            return primaryResult
        }
    }

    /// Convenience accessor for read-only status/CLI fallback.
    public func loadState() -> PersistedState {
        switch loadStateResult() {
        case .valid(let s): return s
        case .missing: return PersistedState()
        case .corrupt(let msg), .ioError(let msg):
            return PersistedState(recoveryRequired: true, lastError: msg)
        }
    }

    public func saveState(_ state: PersistedState) throws {
        // Validate state invariants BEFORE writing recovery documents (P0-R4-01).
        if let invariantErr = state.validateInvariants() {
            throw StateStoreError.invalidState(invariantErr)
        }
        try ensureDirectory()
        let data = try encoder.encode(state)
        try writeAtomicallyAndSync(data: data, to: stateURL, mode: 0o644)
        // Propagate backup persistence errors as post-commit failures (P1-03, P1-R3-05, P1-R4-05).
        do {
            try writeAtomicallyAndSync(data: data, to: stateBackupURL, mode: 0o644)
        } catch let err as StateStoreError {
            switch err {
            case .posixFailure(let op, let code):
                throw StateStoreError.postCommitSyncFailure(operation: "backup(\(op))", code: code)
            default:
                throw err
            }
        }
    }

    public func savePID(_ pid: pid_t) throws {
        try ensureDirectory()
        let data = Data("\(pid)\n".utf8)
        try writeAtomicallyAndSync(data: data, to: pidURL, mode: 0o644)
    }

    public func loadPID() -> pid_t? {
        guard let data = try? readRegularFileNoFollow(at: pidURL),
              let str = String(data: data, encoding: .utf8),
              let val = Int32(str.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return nil
        }
        return val
    }

    /// Acquires an exclusive non-blocking `flock` on `daemon.lock` without TOCTOU (P1-08, P1-09, P1-R3-11, P2-R4-03).
    public func acquireDaemonLock() throws -> Int32? {
        try acquireExclusiveLockFile(at: lockURL, mode: 0o644, label: "daemon.lock")
    }

    /// Acquires exclusive `daemon.lock` within a monotonic deadline, throwing `.daemonLockBusy` on timeout
    /// and propagating invalid-file or I/O errors (never failing open).
    public func acquireDaemonLock(timeoutSeconds: TimeInterval) throws -> Int32 {
        let deadlineNanos = DispatchTime.now().uptimeNanoseconds &+ UInt64(max(0, timeoutSeconds) * 1_000_000_000)
        while true {
            if let fd = try acquireDaemonLock() {
                return fd
            }
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadlineNanos {
                throw StateStoreError.daemonLockBusy
            }
            let remainingMicros = min(UInt64(50_000), (deadlineNanos - now) / 1_000)
            if remainingMicros > 0 {
                usleep(useconds_t(remainingMicros))
            }
        }
    }

    /// Acquires exclusive `daemon.lock` AND coordinates with any pre-existing legacy support-directory
    /// `daemon.lock` from `d1287fb` without creating the support directory (R3-P1-01).
    public func acquireDaemonLockLease() throws -> DaemonLockHandle? {
        guard let primaryFD = try acquireExclusiveLockFile(at: lockURL, mode: 0o644, label: "daemon.lock") else {
            return nil
        }
        guard legacyLockURL.standardizedFileURL.path != lockURL.standardizedFileURL.path else {
            return DaemonLockHandle(primaryFD: primaryFD, legacyFD: nil)
        }
        let lfd = open(legacyLockURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if lfd < 0 {
            let err = errno
            if err == ENOENT || err == ENOTDIR {
                return DaemonLockHandle(primaryFD: primaryFD, legacyFD: nil)
            }
            _ = flock(primaryFD, LOCK_UN)
            _ = close(primaryFD)
            if err == ELOOP {
                throw StateStoreError.insecurePath("\(legacyLockURL.path) is a symlink")
            }
            throw StateStoreError.posixFailure(operation: "open(legacy daemon.lock)", code: err)
        }
        var st = stat()
        guard fstat(lfd, &st) == 0 else {
            let err = errno
            _ = close(lfd)
            _ = flock(primaryFD, LOCK_UN)
            _ = close(primaryFD)
            throw StateStoreError.posixFailure(operation: "fstat(legacy daemon.lock)", code: err)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            _ = close(lfd)
            _ = flock(primaryFD, LOCK_UN)
            _ = close(primaryFD)
            throw StateStoreError.insecurePath("\(legacyLockURL.path) is not a regular file")
        }
        if SystemInfo.isRoot && st.st_uid != 0 {
            _ = close(lfd)
            _ = flock(primaryFD, LOCK_UN)
            _ = close(primaryFD)
            throw StateStoreError.insecurePath("Pre-existing \(legacyLockURL.path) is not owned by root (uid=\(st.st_uid))")
        }
        if flock(lfd, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            _ = close(lfd)
            _ = flock(primaryFD, LOCK_UN)
            _ = close(primaryFD)
            if err == EWOULDBLOCK || err == EAGAIN {
                return nil
            }
            throw StateStoreError.posixFailure(operation: "flock(legacy daemon.lock)", code: err)
        }
        return DaemonLockHandle(primaryFD: primaryFD, legacyFD: lfd)
    }

    public func acquireDaemonLockLease(timeoutSeconds: TimeInterval) throws -> DaemonLockHandle {
        let deadlineNanos = DispatchTime.now().uptimeNanoseconds &+ UInt64(max(0, timeoutSeconds) * 1_000_000_000)
        while true {
            if let lease = try acquireDaemonLockLease() {
                return lease
            }
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadlineNanos {
                throw StateStoreError.daemonLockBusy
            }
            let remainingMicros = min(UInt64(50_000), (deadlineNanos - now) / 1_000)
            if remainingMicros > 0 {
                usleep(useconds_t(remainingMicros))
            }
        }
    }

    /// Acquires the root-owned lifecycle lock (`lifecycle.lock`) to serialize install, uninstall, and offline restore.
    public func acquireLifecycleLock(timeoutSeconds: TimeInterval = 5.0) throws -> Int32 {
        let deadlineNanos = DispatchTime.now().uptimeNanoseconds &+ UInt64(max(0, timeoutSeconds) * 1_000_000_000)
        while true {
            if let fd = try acquireExclusiveLockFile(at: lifecycleLockURL, mode: 0o600, label: "lifecycle.lock") {
                return fd
            }
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadlineNanos {
                throw StateStoreError.lifecycleLockBusy
            }
            let remainingMicros = min(UInt64(50_000), (deadlineNanos - now) / 1_000)
            if remainingMicros > 0 {
                usleep(useconds_t(remainingMicros))
            }
        }
    }

    public func withExclusiveLifecycleLock<T>(timeoutSeconds: TimeInterval = 5.0, _ body: () throws -> T) throws -> T {
        let fd = try acquireLifecycleLock(timeoutSeconds: timeoutSeconds)
        defer {
            _ = flock(fd, LOCK_UN)
            _ = close(fd)
        }
        return try body()
    }

    private func acquireExclusiveLockFile(at url: URL, mode: mode_t, label: String) throws -> Int32? {
        try ensureLockDirectory()

        var createdFresh = false
        var fd = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode)
        if fd >= 0 {
            createdFresh = true
        } else if errno == EEXIST {
            fd = open(url.path, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else {
                if errno == ELOOP {
                    throw StateStoreError.insecurePath("\(url.path) is a symlink")
                }
                throw StateStoreError.posixFailure(operation: "open(\(label))", code: errno)
            }
        } else {
            throw StateStoreError.posixFailure(operation: "open(\(label))", code: errno)
        }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let err = errno
            _ = close(fd)
            throw StateStoreError.posixFailure(operation: "fstat(\(label))", code: err)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            _ = close(fd)
            throw StateStoreError.insecurePath("\(url.path) is not a regular file")
        }
        if SystemInfo.isRoot {
            if !createdFresh && st.st_uid != 0 {
                _ = close(fd)
                throw StateStoreError.insecurePath("Pre-existing \(url.path) is not owned by root (uid=\(st.st_uid))")
            }
            if createdFresh && fchown(fd, 0, 0) != 0 {
                let err = errno
                _ = close(fd)
                throw StateStoreError.posixFailure(operation: "fchown(\(label))", code: err)
            }
            if fchmod(fd, mode) != 0 {
                let err = errno
                _ = close(fd)
                throw StateStoreError.posixFailure(operation: "fchmod(\(label))", code: err)
            }
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            _ = close(fd)
            if err == EWOULDBLOCK || err == EAGAIN {
                return nil
            }
            throw StateStoreError.posixFailure(operation: "flock(\(label))", code: err)
        }
        return fd
    }

    public func withExclusiveOfflineLock<T>(_ body: () throws -> T) throws -> T {
        guard let lease = try acquireDaemonLockLease() else {
            throw StateStoreError.daemonLockBusy
        }
        defer {
            lease.release()
        }
        return try body()
    }

    /// Non-mutating read-only status probe (for `hodor status` fallback display only; never used for lifecycle gating).
    public func isDaemonLockHeld() -> Bool {
        if isLockFileHeld(at: lockURL) {
            return true
        }
        if legacyLockURL.standardizedFileURL.path != lockURL.standardizedFileURL.path,
           isLockFileHeld(at: legacyLockURL) {
            return true
        }
        return false
    }

    private func isLockFileHeld(at url: URL) -> Bool {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { _ = close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return false
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            return errno == EWOULDBLOCK || errno == EAGAIN
        }
        _ = flock(fd, LOCK_UN)
        return false
    }

    private func readRegularFileNoFollow(at url: URL) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            throw StateStoreError.posixFailure(operation: "open(\(url.lastPathComponent))", code: errno)
        }
        defer { _ = close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw StateStoreError.posixFailure(operation: "fstat(\(url.lastPathComponent))", code: errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw StateStoreError.insecurePath("\(url.lastPathComponent) is not a regular file")
        }
        if SystemInfo.isRoot {
            guard st.st_uid == 0 else {
                throw StateStoreError.insecurePath("\(url.lastPathComponent) is not owned by root (uid=\(st.st_uid))")
            }
            guard (st.st_mode & 0o022) == 0 else {
                throw StateStoreError.insecurePath("\(url.lastPathComponent) has insecure group/world write permissions")
            }
        }

        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw StateStoreError.posixFailure(operation: "read(\(url.lastPathComponent))", code: errno)
            }
            if n == 0 { break }
            result.append(buffer, count: n)
        }
        return result
    }

    private func decodeStateFile(at url: URL) -> StateLoadResult {
        var st = stat()
        if lstat(url.path, &st) != 0 {
            if errno == ENOENT { return .missing }
            return .ioError("Cannot stat \(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return .corrupt("\(url.lastPathComponent) is not a regular file")
        }
        let data: Data
        do {
            data = try readRegularFileNoFollow(at: url)
        } catch let err as StateStoreError {
            if case .insecurePath(let msg) = err {
                return .corrupt(msg)
            }
            return .ioError("Cannot read \(url.lastPathComponent): \(err.localizedDescription)")
        } catch {
            return .ioError("Cannot read \(url.lastPathComponent): \(error.localizedDescription)")
        }
        do {
            let decoded = try decoder.decode(PersistedState.self, from: data)
            if let invariantErr = decoded.validateInvariants() {
                return .corrupt(invariantErr)
            }
            return .valid(decoded)
        } catch {
            return .corrupt("Failed to decode \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private func writeAtomicallyAndSync(data: Data, to destination: URL, mode: mode_t) throws {
        let tmpName = ".\(destination.lastPathComponent).tmp.\(UUID().uuidString)"
        let tmpURL = destination.deletingLastPathComponent().appendingPathComponent(tmpName)

        // Include O_NONBLOCK for defensive consistency across all open() calls (P2-R4-03).
        let fd = open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK, mode)
        guard fd >= 0 else {
            throw StateStoreError.posixFailure(operation: "open(tmp)", code: errno)
        }

        var closed = false
        defer {
            if !closed {
                _ = close(fd)
                unlink(tmpURL.path)
            }
        }

        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw StateStoreError.posixFailure(operation: "write(tmp)", code: errno)
                }
                remaining -= written
                offset += written
            }
        }

        if SystemInfo.isRoot {
            if fchown(fd, 0, 0) != 0 {
                throw StateStoreError.posixFailure(operation: "fchown(tmp)", code: errno)
            }
        }
        if fchmod(fd, mode) != 0 {
            throw StateStoreError.posixFailure(operation: "fchmod(tmp)", code: errno)
        }

        if fcntl(fd, F_FULLFSYNC) != 0 {
            if fsync(fd) != 0 {
                throw StateStoreError.posixFailure(operation: "fsync(tmp)", code: errno)
            }
        }

        if close(fd) != 0 {
            closed = true
            unlink(tmpURL.path)
            throw StateStoreError.posixFailure(operation: "close(tmp)", code: errno)
        }
        closed = true

        if rename(tmpURL.path, destination.path) != 0 {
            let err = errno
            unlink(tmpURL.path)
            throw StateStoreError.posixFailure(operation: "rename", code: err)
        }

        let dirPath = destination.deletingLastPathComponent().path
        let dirFD = open(dirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK)
        guard dirFD >= 0 else {
            throw StateStoreError.postCommitSyncFailure(operation: "open(parentDir)", code: errno)
        }
        defer { _ = close(dirFD) }
        if fsync(dirFD) != 0 {
            throw StateStoreError.postCommitSyncFailure(operation: "fsync(parentDir)", code: errno)
        }
    }
}
