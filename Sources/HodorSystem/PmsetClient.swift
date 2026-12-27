import Darwin
import Foundation
import HodorCore
import IOKit

public enum PmsetError: Error, LocalizedError, CustomStringConvertible, Sendable {
    case launchFailed(String)
    case nonZeroExit(args: [String], code: Int32, stderr: String)
    case timedOut(args: [String], seconds: TimeInterval)
    case verificationFailed(expected: Bool, actual: Bool?)

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .launchFailed(let msg):
            return "pmset launch failed: \(msg)"
        case .nonZeroExit(let args, let code, let stderr):
            return "pmset \(args.joined(separator: " ")) exited with \(code): \(stderr)"
        case .timedOut(let args, let seconds):
            return "pmset \(args.joined(separator: " ")) timed out after \(String(format: "%.2f", seconds))s"
        case .verificationFailed(let expected, let actual):
            let actualStr = actual.map { $0 ? "1" : "0" } ?? "nil"
            return "SleepDisabled readback mismatch: expected \(expected ? "1" : "0"), got \(actualStr)"
        }
    }
}

public protocol PmsetControlling: PowerControlling {}

public final class PmsetClient: PmsetControlling {
    private static let maxCapturedBytesPerStream = 256 * 1024
    private static let postExitDrainGraceNanos: UInt64 = 80_000_000 // 80ms independent pipe-drain grace after child exit

    private let executablePath: String
    private let timeoutSeconds: TimeInterval
    private let readbackSeconds: TimeInterval

    /// Default 2.0s subprocess timeout + 1.5s readback budget keeps an entire enable transaction
    /// (initial read + set/verify) <= 5.5s, comfortably inside the 10.0s XPC timeout (P1-R4-09).
    public init(
        executablePath: String = "/usr/bin/pmset",
        timeoutSeconds: TimeInterval = 2.0,
        readbackSeconds: TimeInterval = 1.5
    ) {
        self.executablePath = executablePath
        self.timeoutSeconds = timeoutSeconds
        self.readbackSeconds = readbackSeconds
    }

    /// Reads the authoritative kernel `SleepDisabled` state from `IOPMrootDomain` (zero subprocess),
    /// falling back to strict `pmset -g` parsing only if the IORegistry property is unavailable.
    public func readSleepDisabled() -> Bool? {
        readSleepDisabled(deadline: DispatchTime.now() + timeoutSeconds)
    }

    private func readSleepDisabled(deadline: DispatchTime) -> Bool? {
        if let ioKitValue = Self.readSleepDisabledFromIOKit() {
            return ioKitValue
        }
        guard DispatchTime.now() < deadline else { return nil }
        guard let output = try? run(["-g"], deadline: deadline) else { return nil }
        return Self.parseSleepDisabled(from: output)
    }

    public static func readSleepDisabledFromIOKit() -> Bool? {
        let rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard rootDomain != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(rootDomain) }

        guard let prop = IORegistryEntryCreateCFProperty(
            rootDomain,
            "SleepDisabled" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return nil
        }
        return prop as? Bool
    }

    public func setSleepDisabled(_ disabled: Bool) throws {
        let target = disabled ? "1" : "0"
        _ = try run(["-a", "disablesleep", target], deadline: DispatchTime.now() + timeoutSeconds)

        // Mandatory readback verification (P0) bounded by a single strict monotonic deadline (P1-R4-09).
        let readbackDeadline = DispatchTime.now() + readbackSeconds
        var actual: Bool?
        for attempt in 0..<10 {
            guard DispatchTime.now() < readbackDeadline else { break }
            actual = readSleepDisabled(deadline: readbackDeadline)
            if actual == disabled {
                return
            }
            if attempt < 9 {
                let remainingNanos = Int64(readbackDeadline.uptimeNanoseconds) - Int64(DispatchTime.now().uptimeNanoseconds)
                guard remainingNanos > 0 else { break }
                let sleepSec = min(0.025, Double(remainingNanos) / 1_000_000_000.0)
                if sleepSec > 0.001 {
                    Thread.sleep(forTimeInterval: sleepSec)
                }
            }
        }
        throw PmsetError.verificationFailed(expected: disabled, actual: actual)
    }

    public func displaySleepNow() throws {
        _ = try run(["displaysleepnow"], deadline: DispatchTime.now() + timeoutSeconds)
    }

    public func systemSleepNow() throws {
        // Safety guard: refuse to call sleepnow unless SleepDisabled is authoritatively confirmed 0.
        let actual = readSleepDisabled()
        guard actual == false else {
            throw PmsetError.verificationFailed(expected: false, actual: actual)
        }
        _ = try run(["sleepnow"], deadline: DispatchTime.now() + timeoutSeconds)
    }

    /// Strict parser for `pmset -g` output (P0-05).
    public static func parseSleepDisabled(from pmsetOutput: String) -> Bool? {
        var foundValue: Bool?
        for rawLine in pmsetOutput.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            let parts = line.split(whereSeparator: { $0.isWhitespace })
            guard let first = parts.first, first == "SleepDisabled" else { continue }
            guard parts.count == 2 else {
                return nil
            }
            let parsed: Bool
            if parts[1] == "1" {
                parsed = true
            } else if parts[1] == "0" {
                parsed = false
            } else {
                return nil
            }
            if let existing = foundValue, existing != parsed {
                return nil
            }
            foundValue = parsed
        }
        return foundValue
    }

    /// Runs `pmset` using `posix_spawn` + non-blocking `poll(2)` + `read(2)` + synchronous `waitpid`,
    /// eliminating GCD thread/FD leaks, Objective-C `NSException` crashes, and PID-reuse `SIGKILL` races (P0-02).
    @discardableResult
    private func run(_ args: [String], deadline: DispatchTime) throws -> String {
        let startNanos = DispatchTime.now().uptimeNanoseconds
        let deadlineNanos = deadline.uptimeNanoseconds
        guard startNanos < deadlineNanos else {
            throw PmsetError.timedOut(args: args, seconds: 0)
        }
        let budgetSeconds = Double(deadlineNanos - startNanos) / 1_000_000_000.0

        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]
        guard pipe(&stdoutPipe) == 0 else {
            throw PmsetError.launchFailed("Failed to create stdout pipe (errno=\(errno))")
        }
        guard pipe(&stderrPipe) == 0 else {
            _ = close(stdoutPipe[0]); _ = close(stdoutPipe[1])
            throw PmsetError.launchFailed("Failed to create stderr pipe (errno=\(errno))")
        }

        let devNull = open("/dev/null", O_RDONLY | O_CLOEXEC)
        guard devNull >= 0 else {
            _ = close(stdoutPipe[0]); _ = close(stdoutPipe[1])
            _ = close(stderrPipe[0]); _ = close(stderrPipe[1])
            throw PmsetError.launchFailed("Failed to open /dev/null (errno=\(errno))")
        }

        for readFD in [stdoutPipe[0], stderrPipe[0]] {
            let flags = fcntl(readFD, F_GETFL)
            guard flags >= 0,
                  fcntl(readFD, F_SETFL, flags | O_NONBLOCK) == 0,
                  fcntl(readFD, F_SETFD, FD_CLOEXEC) == 0 else {
                let err = errno
                _ = close(devNull)
                _ = close(stdoutPipe[0]); _ = close(stdoutPipe[1])
                _ = close(stderrPipe[0]); _ = close(stderrPipe[1])
                throw PmsetError.launchFailed("Failed to configure non-blocking pipe (errno=\(err))")
            }
        }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        posix_spawn_file_actions_adddup2(&fileActions, devNull, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, stdoutPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, stderrPipe[1], STDERR_FILENO)
        for fd in [devNull, stdoutPipe[0], stdoutPipe[1], stderrPipe[0], stderrPipe[1]] where fd > STDERR_FILENO {
            posix_spawn_file_actions_addclose(&fileActions, fd)
        }

        var spawnAttr: posix_spawnattr_t?
        posix_spawnattr_init(&spawnAttr)
        defer { posix_spawnattr_destroy(&spawnAttr) }
        posix_spawnattr_setflags(&spawnAttr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))

        let argvStrings = [executablePath] + args
        var cArgs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        cArgs.append(nil)
        defer {
            for ptr in cArgs where ptr != nil {
                free(ptr)
            }
        }

        var pid: pid_t = 0
        let spawnRC = posix_spawn(&pid, executablePath, &fileActions, &spawnAttr, &cArgs, environ)

        _ = close(devNull)
        _ = close(stdoutPipe[1])
        _ = close(stderrPipe[1])

        guard spawnRC == 0, pid > 0 else {
            _ = close(stdoutPipe[0])
            _ = close(stderrPipe[0])
            throw PmsetError.launchFailed(String(cString: strerror(spawnRC)))
        }

        var stdoutFD = stdoutPipe[0]
        var stderrFD = stderrPipe[0]

        defer {
            if stdoutFD >= 0 { _ = close(stdoutFD); stdoutFD = -1 }
            if stderrFD >= 0 { _ = close(stderrFD); stderrFD = -1 }
        }

        var stdoutData = Data()
        var stderrData = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var reaped = false
        var wstatus: Int32 = 0
        var waitErrno: Int32 = 0

        func drainAvailable(fd: inout Int32, into buffer: inout Data) {
            guard fd >= 0 else { return }
            var reads = 0
            while reads < 16 {
                reads += 1
                let n = read(fd, &chunk, chunk.count)
                if n > 0 {
                    let remaining = Self.maxCapturedBytesPerStream - buffer.count
                    if remaining > 0 {
                        buffer.append(chunk, count: min(n, remaining))
                    }
                    continue
                }
                if n == 0 {
                    _ = close(fd)
                    fd = -1
                    return
                }
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                _ = close(fd)
                fd = -1
                return
            }
        }

        func pollOnce(timeoutMs: Int32) {
            var fds: [pollfd] = []
            if stdoutFD >= 0 {
                fds.append(pollfd(fd: stdoutFD, events: Int16(POLLIN), revents: 0))
            }
            if stderrFD >= 0 {
                fds.append(pollfd(fd: stderrFD, events: Int16(POLLIN), revents: 0))
            }
            guard !fds.isEmpty else {
                if timeoutMs > 0 {
                    usleep(useconds_t(min(timeoutMs, 10)) * 1_000)
                }
                return
            }
            let rc = fds.withUnsafeMutableBufferPointer { ptr in
                poll(ptr.baseAddress, nfds_t(ptr.count), timeoutMs)
            }
            if rc > 0 {
                for pfd in fds where pfd.revents != 0 {
                    if pfd.fd == stdoutFD {
                        drainAvailable(fd: &stdoutFD, into: &stdoutData)
                    } else if pfd.fd == stderrFD {
                        drainAvailable(fd: &stderrFD, into: &stderrData)
                    }
                }
            }
        }

        func tryReapNonBlocking() {
            guard !reaped else { return }
            while true {
                let r = waitpid(pid, &wstatus, WNOHANG)
                if r == pid {
                    reaped = true
                    return
                }
                if r == 0 {
                    return
                }
                if errno == EINTR { continue }
                waitErrno = errno
                reaped = true
                return
            }
        }

        while !reaped {
            tryReapNonBlocking()
            if reaped { break }

            let nowNanos = DispatchTime.now().uptimeNanoseconds
            if nowNanos >= deadlineNanos {
                break
            }
            let remainingMs = Int32(min(UInt64(10), max(UInt64(1), (deadlineNanos - nowNanos) / 1_000_000)))
            pollOnce(timeoutMs: remainingMs)
        }

        if !reaped {
            // Re-check synchronously before signaling so we never signal a reaped/reused PID (P0-02).
            tryReapNonBlocking()
        }

        if !reaped {
            _ = kill(pid, SIGTERM)
            let termDeadline = DispatchTime.now().uptimeNanoseconds &+ 50_000_000 // 50ms grace
            while !reaped && DispatchTime.now().uptimeNanoseconds < termDeadline {
                tryReapNonBlocking()
                if !reaped { usleep(2_000) }
            }
            if !reaped {
                _ = kill(pid, SIGKILL)
                let killDeadline = DispatchTime.now().uptimeNanoseconds &+ 500_000_000
                while !reaped && DispatchTime.now().uptimeNanoseconds < killDeadline {
                    tryReapNonBlocking()
                    if !reaped { usleep(2_000) }
                }
            }
            if !reaped {
                let orphanPID = pid
                DispatchQueue.global(qos: .utility).async {
                    var status: Int32 = 0
                    while waitpid(orphanPID, &status, 0) < 0 && errno == EINTR {}
                }
            }
            throw PmsetError.timedOut(args: args, seconds: budgetSeconds)
        }

        // Independent short grace window to drain any already-buffered output after normal child exit (P0-02).
        let drainDeadline = DispatchTime.now().uptimeNanoseconds &+ Self.postExitDrainGraceNanos
        drainAvailable(fd: &stdoutFD, into: &stdoutData)
        drainAvailable(fd: &stderrFD, into: &stderrData)
        while stdoutFD >= 0 || stderrFD >= 0 {
            let nowNanos = DispatchTime.now().uptimeNanoseconds
            if nowNanos >= drainDeadline { break }
            let remainingMs = Int32(min(UInt64(10), max(UInt64(1), (drainDeadline - nowNanos) / 1_000_000)))
            pollOnce(timeoutMs: remainingMs)
        }

        guard waitErrno == 0 else {
            throw PmsetError.launchFailed("waitpid failed: \(String(cString: strerror(waitErrno))) (errno=\(waitErrno))")
        }

        let stdoutStr = String(decoding: stdoutData, as: UTF8.self)
        let stderrStr = String(decoding: stderrData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)

        let exitedNormally = (wstatus & 0x7f) == 0
        let exitCode: Int32 = exitedNormally ? ((wstatus >> 8) & 0xff) : (128 + (wstatus & 0x7f))
        guard exitedNormally, exitCode == 0 else {
            throw PmsetError.nonZeroExit(args: args, code: exitCode, stderr: stderrStr)
        }

        return stdoutStr
    }
}
