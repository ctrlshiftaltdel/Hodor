import CryptoKit
import Darwin
import Foundation
import MachO

public struct FileStatIdentity: Sendable, Equatable {
    public let inode: UInt64
    public let size: Int64
    public let mtimeSec: Int
    public let mtimeNsec: Int

    public init(inode: UInt64, size: Int64, mtimeSec: Int, mtimeNsec: Int) {
        self.inode = inode
        self.size = size
        self.mtimeSec = mtimeSec
        self.mtimeNsec = mtimeNsec
    }
}

public enum BinaryIdentity {
    private static let chunkSize = 65_536

    /// Validates a 64-character lowercase hexadecimal SHA-256 digest string.
    public static func isValidSHA256Hex(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 64 else { return false }
        for b in bytes {
            let isDigit = (b >= 0x30 && b <= 0x39)
            let isLowerHex = (b >= 0x61 && b <= 0x66)
            if !isDigit && !isLowerHex { return false }
        }
        return true
    }

    /// Returns the canonical, symlink-resolved path of the currently executing binary
    /// using `_NSGetExecutablePath` followed by `realpath`.
    public static func currentExecutablePath() -> String? {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        guard size > 0 else { return nil }

        var buffer = [CChar](repeating: 0, count: Int(size))
        let rc = buffer.withUnsafeMutableBufferPointer { ptr -> Int32 in
            guard let base = ptr.baseAddress else { return -1 }
            return _NSGetExecutablePath(base, &size)
        }
        guard rc == 0 else { return nil }

        guard let resolvedPtr = realpath(buffer, nil) else {
            return String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        defer { free(resolvedPtr) }
        return String(cString: resolvedPtr)
    }

    /// Reads `lstat` file identity (inode, size, mtime) for a regular file without following symlinks.
    public static func regularFileIdentity(atPath path: String) -> FileStatIdentity? {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        return FileStatIdentity(
            inode: st.st_ino,
            size: st.st_size,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec
        )
    }

    /// Computes lowercase hex SHA-256 of a regular file at `path` in 64KB streaming chunks.
    /// Uses `O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC` so FIFOs, symlinks, and special files are rejected without blocking.
    public static func sha256Hex(atPath path: String) -> String? {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { _ = close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }

        return sha256Hex(fileDescriptor: fd)
    }

    /// Computes lowercase hex SHA-256 by streaming from an already-validated regular file descriptor.
    public static func sha256Hex(fileDescriptor fd: Int32) -> String? {
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while true {
            let n = buffer.withUnsafeMutableBytes { rawBuf -> ssize_t in
                guard let base = rawBuf.baseAddress else { return -1 }
                return read(fd, base, chunkSize)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            buffer.withUnsafeBytes { rawBuf in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: rawBuf.prefix(n)))
            }
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Atomically copies a regular file from `sourcePath` to `destinationPath` using a single opened
    /// source descriptor (preventing TOCTOU between read and copy), sets permissions/ownership,
    /// fsyncs, and returns the exact SHA-256 of the bytes written.
    public static func copyRegularFileAtomically(
        from sourcePath: String,
        to destinationPath: String,
        mode: mode_t = 0o755,
        ownerUID: uid_t? = nil,
        ownerGID: gid_t? = nil,
        requireRootOwnedNonWritable: Bool = false
    ) throws -> String {
        let srcFD = open(sourcePath, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard srcFD >= 0 else {
            throw StateStoreError.posixFailure(operation: "open(source)", code: errno)
        }
        defer { _ = close(srcFD) }

        var srcStat = stat()
        guard fstat(srcFD, &srcStat) == 0 else {
            throw StateStoreError.posixFailure(operation: "fstat(source)", code: errno)
        }
        guard (srcStat.st_mode & S_IFMT) == S_IFREG else {
            throw StateStoreError.insecurePath("Source binary \(sourcePath) is not a regular file")
        }
        if requireRootOwnedNonWritable {
            guard srcStat.st_uid == 0 else {
                throw StateStoreError.insecurePath("Source file \(sourcePath) is not owned by root (uid=\(srcStat.st_uid))")
            }
            guard (srcStat.st_mode & 0o022) == 0 else {
                throw StateStoreError.insecurePath("Source file \(sourcePath) has insecure group/world write permissions")
            }
        }

        let destURL = URL(fileURLWithPath: destinationPath)
        let tmpPath = destURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(destURL.lastPathComponent).install.\(getpid()).\(UUID().uuidString)")
            .path

        let dstFD = open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode)
        guard dstFD >= 0 else {
            throw StateStoreError.posixFailure(operation: "open(tmpBinary)", code: errno)
        }
        var closedDst = false
        defer {
            if !closedDst {
                _ = close(dstFD)
                unlink(tmpPath)
            }
        }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while true {
            let n = buffer.withUnsafeMutableBytes { rawBuf -> ssize_t in
                guard let base = rawBuf.baseAddress else { return -1 }
                return read(srcFD, base, chunkSize)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw StateStoreError.posixFailure(operation: "read(source)", code: errno)
            }
            if n == 0 { break }

            buffer.withUnsafeBytes { rawBuf in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: rawBuf.prefix(n)))
            }

            var writtenTotal = 0
            while writtenTotal < n {
                let w = buffer.withUnsafeBytes { rawBuf -> ssize_t in
                    guard let base = rawBuf.baseAddress else { return -1 }
                    return write(dstFD, base.advanced(by: writtenTotal), n - writtenTotal)
                }
                if w < 0 {
                    if errno == EINTR { continue }
                    throw StateStoreError.posixFailure(operation: "write(tmpBinary)", code: errno)
                }
                writtenTotal += w
            }
        }

        if let uid = ownerUID, let gid = ownerGID {
            if fchown(dstFD, uid, gid) != 0 {
                throw StateStoreError.posixFailure(operation: "fchown(tmpBinary)", code: errno)
            }
        }
        if fchmod(dstFD, mode) != 0 {
            throw StateStoreError.posixFailure(operation: "fchmod(tmpBinary)", code: errno)
        }
        if fcntl(dstFD, F_FULLFSYNC) != 0 {
            if fsync(dstFD) != 0 {
                throw StateStoreError.posixFailure(operation: "fsync(tmpBinary)", code: errno)
            }
        }
        if close(dstFD) != 0 {
            closedDst = true
            unlink(tmpPath)
            throw StateStoreError.posixFailure(operation: "close(tmpBinary)", code: errno)
        }
        closedDst = true

        if rename(tmpPath, destinationPath) != 0 {
            let err = errno
            unlink(tmpPath)
            throw StateStoreError.posixFailure(operation: "rename(binary)", code: err)
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
