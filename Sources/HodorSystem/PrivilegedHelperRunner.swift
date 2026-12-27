import Darwin
import Foundation

public enum PrivilegedHelperSubcommand: String, Sendable, Equatable, CaseIterable {
    case install
    case uninstall
    case restore
}

public enum PrivilegedHelperValidationError: Error, LocalizedError, Equatable, Sendable {
    case notAbsolutePath
    case containsControlCharacters
    case notRegularFile
    case notExecutable
    case invalidExpectedSHA256

    public var errorDescription: String? {
        switch self {
        case .notAbsolutePath:
            return "Helper path must be an absolute path."
        case .containsControlCharacters:
            return "Helper path contains forbidden control characters."
        case .notRegularFile:
            return "Helper path must point to a regular file (symlinks and directories are rejected)."
        case .notExecutable:
            return "Helper binary is not executable."
        case .invalidExpectedSHA256:
            return "Expected helper SHA-256 digest is missing or malformed."
        }
    }
}

public enum PrivilegedHelperOutcome: Sendable, Equatable {
    case succeeded(stdout: String, stderr: String)
    case cancelled
    case authorizationDenied
    case timedOut
    case failed(exitCode: Int32, message: String)
}

/// Safe, injection-proof, TOCTOU-hardened privileged helper runner using `/usr/bin/osascript`
/// with static `on run argv`, root-owned staging + SHA-256 verification prior to execution,
/// and POSIX process-group isolation (`POSIX_SPAWN_SETPGROUP`) for clean timeout termination.
public enum PrivilegedHelperRunner {
    public static let defaultTimeoutSeconds: TimeInterval = 120.0
    private static let maxCapturedBytesPerStream = 256 * 1024
    private static let postExitDrainGraceNanos: UInt64 = 100_000_000 // 100ms independent pipe-drain grace after child exit

    /// Static shell bootstrap executed as root: stages the helper into a root-only `0700` directory
    /// under `/var/root`, verifies its SHA-256 against `$3`, restores `umask 022`, and executes ONLY
    /// the root-owned staged copy. Untrusted paths are passed solely as positional parameters (`$1`, `$2`, `$3`).
    /// Hardened against `uchg`/xattr inheritance (`cp -X`, `chflags -R nouchg`) and signal leaks (P0-06, P1-08).
    private static let rootStageBootstrapShell = """
    umask 077
    stage_dir=$(/usr/bin/mktemp -d /var/root/hodor-stage.XXXXXX) || exit 71
    cleanup() { /usr/bin/chflags -R nouchg -- "$stage_dir" 2>/dev/null || true; /bin/rm -rf -- "$stage_dir"; }
    trap 'cleanup' EXIT
    trap 'cleanup; exit 129' HUP
    trap 'cleanup; exit 130' INT
    trap 'cleanup; exit 143' TERM
    [ -f "$1" ] && [ ! -L "$1" ] || exit 72
    /bin/cp -X -- "$1" "$stage_dir/helper" || exit 73
    /usr/sbin/chown 0:0 "$stage_dir/helper" && /bin/chmod 0700 "$stage_dir/helper" || exit 74
    actual=$(/usr/bin/shasum -a 256 -- "$stage_dir/helper" | /usr/bin/awk '{print $1}') || exit 75
    if [ "$actual" != "$3" ]; then
        echo "Helper integrity verification failed" >&2
        exit 75
    fi
    umask 022
    "$stage_dir/helper" "$2"
    """

    /// Static constant AppleScript that never interpolates untrusted strings into source code.
    private static let privilegedScript = """
    on run argv
        set bootstrapShell to item 1 of argv
        set helperPath to item 2 of argv
        set subcommand to item 3 of argv
        set expectedHash to item 4 of argv
        set cmd to "/bin/sh -eu -c " & (quoted form of bootstrapShell) & " _ " & (quoted form of helperPath) & " " & (quoted form of subcommand) & " " & (quoted form of expectedHash)
        do shell script cmd with administrator privileges
    end run
    """

    /// Non-privileged variant used strictly for unit testing argument escaping & injection safety.
    public static let nonPrivilegedTestScript = """
    on run argv
        set helperPath to item 1 of argv
        set subcommand to item 2 of argv
        set cmd to (quoted form of helperPath) & " " & (quoted form of subcommand)
        do shell script cmd
    end run
    """

    /// Non-privileged staged-verification variant for unit testing SHA-256 verification prior to execution.
    public static let nonPrivilegedStageTestScript = """
    on run argv
        set stageBase to item 1 of argv
        set helperPath to item 2 of argv
        set subcommand to item 3 of argv
        set expectedHash to item 4 of argv
        set bootstrapShell to "umask 077; stage_dir=$(/usr/bin/mktemp -d \\"$1/hodor-stage.XXXXXX\\") || exit 71; cleanup() { /usr/bin/chflags -R nouchg -- \\"$stage_dir\\" 2>/dev/null || true; /bin/rm -rf -- \\"$stage_dir\\"; }; trap 'cleanup' EXIT; trap 'cleanup; exit 129' HUP; trap 'cleanup; exit 130' INT; trap 'cleanup; exit 143' TERM; [ -f \\"$2\\" ] && [ ! -L \\"$2\\" ] || exit 72; /bin/cp -X -- \\"$2\\" \\"$stage_dir/helper\\" || exit 73; /bin/chmod 0700 \\"$stage_dir/helper\\" || exit 74; actual=$(/usr/bin/shasum -a 256 -- \\"$stage_dir/helper\\" | /usr/bin/awk '{print $1}') || exit 75; if [ \\"$actual\\" != \\"$4\\" ]; then echo 'Helper integrity verification failed' >&2; exit 75; fi; umask 022; \\"$stage_dir/helper\\" \\"$3\\""
        set cmd to "/bin/sh -eu -c " & (quoted form of bootstrapShell) & " _ " & (quoted form of stageBase) & " " & (quoted form of helperPath) & " " & (quoted form of subcommand) & " " & (quoted form of expectedHash)
        do shell script cmd
    end run
    """

    /// Strictly validates that `path` is an absolute path with no NUL/LF/CR UTF-8 bytes
    /// (defeating Swift grapheme-cluster CRLF bypass), is a regular file (`lstat`), and is executable.
    public static func validateHelperPath(_ path: String) throws -> String {
        guard !path.isEmpty, path.hasPrefix("/") else {
            throw PrivilegedHelperValidationError.notAbsolutePath
        }
        for byte in path.utf8 {
            if byte == 0x00 || byte == 0x0A || byte == 0x0D {
                throw PrivilegedHelperValidationError.containsControlCharacters
            }
        }
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw PrivilegedHelperValidationError.notRegularFile
        }
        guard access(path, X_OK) == 0 else {
            throw PrivilegedHelperValidationError.notExecutable
        }
        return path
    }

    /// Parses the authoritative AppleScript error code from the final non-empty line of `osascript` stderr
    /// (e.g. `(-128)`, `(-60006)`, `(-60005)`). Never skips past a positive final exit code to match an earlier line.
    public static func parseAppleScriptErrorCode(fromStderr stderr: String) -> Int? {
        guard let lastLine = stderr
            .split(whereSeparator: \.isNewline)
            .reversed()
            .first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            return nil
        }
        let trimmed = lastLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix(")"), let openParen = trimmed.lastIndex(of: "(") else {
            return nil
        }
        let innerStart = trimmed.index(after: openParen)
        let innerEnd = trimmed.index(before: trimmed.endIndex)
        guard innerStart < innerEnd else { return nil }
        let codeStr = String(trimmed[innerStart..<innerEnd])
        guard let code = Int(codeStr), code < 0 else {
            return nil
        }
        return code
    }

    /// Locale-independent classification of AppleScript authorization cancellation (`-128`, `-60006`)
    /// vs authorization denial (`-60005`).
    public static func classifyErrorStderr(_ stderr: String) -> PrivilegedHelperOutcome? {
        guard let code = parseAppleScriptErrorCode(fromStderr: stderr) else {
            return nil
        }
        switch code {
        case -128, -60006:
            return .cancelled
        case -60005:
            return .authorizationDenied
        default:
            return nil
        }
    }

    /// Executes the validated helper binary with a whitelisted subcommand and mandatory SHA-256 verification
    /// inside a root-owned staging directory.
    public static func run(
        helperURL: URL,
        subcommand: PrivilegedHelperSubcommand,
        expectedSHA256: String,
        timeoutSeconds: TimeInterval = defaultTimeoutSeconds
    ) -> PrivilegedHelperOutcome {
        let validatedPath: String
        do {
            validatedPath = try validateHelperPath(helperURL.path)
            guard BinaryIdentity.isValidSHA256Hex(expectedSHA256) else {
                throw PrivilegedHelperValidationError.invalidExpectedSHA256
            }
        } catch {
            return .failed(exitCode: -1, message: error.localizedDescription)
        }

        return runOsascript(
            script: privilegedScript,
            arguments: [rootStageBootstrapShell, validatedPath, subcommand.rawValue, expectedSHA256],
            timeoutSeconds: timeoutSeconds
        )
    }

    /// Builds a self-verifying, root-staged shell command using the same SHA-256 staging bootstrap as
    /// in-app privileged execution so copied terminal commands uphold the identical trust boundary (P0-01).
    public static func stagedShellCommand(
        helperPath: String,
        subcommand: PrivilegedHelperSubcommand,
        expectedSHA256: String
    ) throws -> String {
        let validatedPath = try validateHelperPath(helperPath)
        guard BinaryIdentity.isValidSHA256Hex(expectedSHA256) else {
            throw PrivilegedHelperValidationError.invalidExpectedSHA256
        }
        let quotedBootstrap = posixShellQuoted(rootStageBootstrapShell)
        let quotedHelper = posixShellQuoted(validatedPath)
        let quotedSubcommand = posixShellQuoted(subcommand.rawValue)
        let quotedHash = posixShellQuoted(expectedSHA256)
        return "sudo /bin/sh -eu -c \(quotedBootstrap) _ \(quotedHelper) \(quotedSubcommand) \(quotedHash)"
    }

    private static func posixShellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Runs `/usr/bin/osascript` in its own POSIX process group (`POSIX_SPAWN_SETPGROUP`) with
    /// non-blocking `poll(2)` stdout/stderr draining and monotonic timeout (`SIGTERM` -> 200ms -> `SIGKILL` to `-pgid`).
    public static func runOsascript(
        script: String,
        arguments: [String],
        timeoutSeconds: TimeInterval = defaultTimeoutSeconds
    ) -> PrivilegedHelperOutcome {
        let argvStrings = ["/usr/bin/osascript", "-e", script, "--"] + arguments
        return runProcessInOwnGroup(
            executablePath: "/usr/bin/osascript",
            argvStrings: argvStrings,
            timeoutSeconds: timeoutSeconds,
            classifyAppleScriptErrors: true
        )
    }

    /// Low-level `posix_spawn` runner that places the child in its own process group (`pgid = pid`),
    /// drains stdout/stderr with non-blocking `poll(2)` + `read(2)` (deterministically closing FDs on
    /// completion or timeout without blocking global GCD threads, P0-02), and explicitly propagates
    /// `waitpid` errors instead of interpreting an uninitialized status as exit 0 (R2-P1-04).
    public static func runProcessInOwnGroup(
        executablePath: String,
        argvStrings: [String],
        timeoutSeconds: TimeInterval,
        classifyAppleScriptErrors: Bool = false
    ) -> PrivilegedHelperOutcome {
        guard timeoutSeconds > 0 else {
            return .timedOut
        }
        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]
        guard pipe(&stdoutPipe) == 0 else {
            return .failed(exitCode: -1, message: "Failed to create stdout pipe (errno=\(errno))")
        }
        guard pipe(&stderrPipe) == 0 else {
            _ = close(stdoutPipe[0])
            _ = close(stdoutPipe[1])
            return .failed(exitCode: -1, message: "Failed to create stderr pipe (errno=\(errno))")
        }

        let devNull = open("/dev/null", O_RDONLY | O_CLOEXEC)
        guard devNull >= 0 else {
            _ = close(stdoutPipe[0]); _ = close(stdoutPipe[1])
            _ = close(stderrPipe[0]); _ = close(stderrPipe[1])
            return .failed(exitCode: -1, message: "Failed to open /dev/null (errno=\(errno))")
        }

        for readFD in [stdoutPipe[0], stderrPipe[0]] {
            let fl = fcntl(readFD, F_GETFL)
            guard fl >= 0,
                  fcntl(readFD, F_SETFL, fl | O_NONBLOCK) == 0,
                  fcntl(readFD, F_SETFD, FD_CLOEXEC) == 0 else {
                let err = errno
                _ = close(devNull)
                _ = close(stdoutPipe[0]); _ = close(stdoutPipe[1])
                _ = close(stderrPipe[0]); _ = close(stderrPipe[1])
                return .failed(exitCode: -1, message: "Failed to configure non-blocking pipe (errno=\(err))")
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

        let flags: Int16 = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        posix_spawnattr_setflags(&spawnAttr, flags)
        posix_spawnattr_setpgroup(&spawnAttr, 0)

        var cArgs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        cArgs.append(nil)
        defer {
            for ptr in cArgs where ptr != nil {
                free(ptr)
            }
        }

        var pid: pid_t = 0
        let spawnRC = posix_spawn(&pid, executablePath, &fileActions, &spawnAttr, &cArgs, environ)

        // Parent closes write ends and /dev/null immediately.
        _ = close(devNull)
        _ = close(stdoutPipe[1])
        _ = close(stderrPipe[1])

        guard spawnRC == 0, pid > 0 else {
            _ = close(stdoutPipe[0])
            _ = close(stderrPipe[0])
            return .failed(exitCode: -1, message: "posix_spawn failed: \(String(cString: strerror(spawnRC)))")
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
        let spawnedPID = pid
        var reaped = false
        var waitRC: pid_t = -1
        var wstatus: Int32 = 0
        var waitErrno: Int32 = 0

        func drainAvailable(fd: inout Int32, into buffer: inout Data, keepTail: Bool) {
            guard fd >= 0 else { return }
            var reads = 0
            while reads < 16 {
                reads += 1
                let n = read(fd, &chunk, chunk.count)
                if n > 0 {
                    if keepTail {
                        buffer.append(chunk, count: n)
                        if buffer.count > maxCapturedBytesPerStream {
                            buffer.removeFirst(buffer.count - maxCapturedBytesPerStream)
                        }
                    } else {
                        let remaining = maxCapturedBytesPerStream - buffer.count
                        if remaining > 0 {
                            buffer.append(chunk, count: min(n, remaining))
                        }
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
                        drainAvailable(fd: &stdoutFD, into: &stdoutData, keepTail: false)
                    } else if pfd.fd == stderrFD {
                        drainAvailable(fd: &stderrFD, into: &stderrData, keepTail: true)
                    }
                }
            }
        }

        func tryReapNonBlocking() {
            guard !reaped else { return }
            while true {
                let r = waitpid(spawnedPID, &wstatus, WNOHANG)
                if r == spawnedPID {
                    waitRC = r
                    reaped = true
                    return
                }
                if r == 0 {
                    return
                }
                if errno == EINTR { continue }
                waitRC = r
                waitErrno = errno
                reaped = true
                return
            }
        }

        let deadlineNanos = DispatchTime.now().uptimeNanoseconds &+ UInt64(timeoutSeconds * 1_000_000_000)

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
            tryReapNonBlocking()
        }

        if !reaped {
            let termGraceNanos = UInt64(min(0.2, max(0.01, timeoutSeconds * 0.5)) * 1_000_000_000)
            let killGraceNanos = UInt64(min(1.0, max(0.05, timeoutSeconds)) * 1_000_000_000)
            Self.terminateTimedOutProcessGroup(
                pid: spawnedPID,
                termGraceNanos: termGraceNanos,
                killGraceNanos: killGraceNanos,
                probeUnreaped: { targetPID in
                    var siginfo = siginfo_t()
                    let rc = waitid(P_PID, id_t(targetPID), &siginfo, WEXITED | WNOHANG | WNOWAIT)
                    if rc == 0 {
                        return siginfo.si_pid == targetPID ? .exitedUnreaped : .running
                    }
                    if errno == EINTR {
                        return .eintr
                    }
                    return .lostOwnership
                },
                sendGroupSignal: { pgid, sig in
                    _ = kill(pgid, sig)
                },
                tryReap: {
                    tryReapNonBlocking()
                    return reaped
                },
                scheduleBackgroundReap: {
                    DispatchQueue.global(qos: .utility).async {
                        var status: Int32 = 0
                        while waitpid(spawnedPID, &status, 0) < 0 && errno == EINTR {}
                    }
                }
            )
            return .timedOut
        }

        // Independent short grace window to drain any remaining buffered output after child exit (P0-02).
        let drainDeadline = DispatchTime.now().uptimeNanoseconds &+ postExitDrainGraceNanos
        drainAvailable(fd: &stdoutFD, into: &stdoutData, keepTail: false)
        drainAvailable(fd: &stderrFD, into: &stderrData, keepTail: true)
        while stdoutFD >= 0 || stderrFD >= 0 {
            let nowNanos = DispatchTime.now().uptimeNanoseconds
            if nowNanos >= drainDeadline { break }
            let remainingMs = Int32(min(UInt64(10), max(UInt64(1), (drainDeadline - nowNanos) / 1_000_000)))
            pollOnce(timeoutMs: remainingMs)
        }

        let stdoutStr = String(decoding: stdoutData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let stderrStr = String(decoding: stderrData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)

        guard waitRC == spawnedPID else {
            let errDesc = waitErrno != 0
                ? "\(String(cString: strerror(waitErrno))) (errno=\(waitErrno))"
                : "unexpected waitpid return \(waitRC)"
            return .failed(exitCode: -1, message: "Failed to collect child exit status: \(errDesc)")
        }

        let exitCode: Int32
        if (wstatus & 0x7f) == 0 {
            exitCode = (wstatus >> 8) & 0xff
        } else {
            exitCode = 128 + (wstatus & 0x7f)
        }

        if exitCode == 0 {
            return .succeeded(stdout: stdoutStr, stderr: stderrStr)
        }

        if classifyAppleScriptErrors, let classified = classifyErrorStderr(stderrStr) {
            return classified
        }

        let combined = [stderrStr, stdoutStr].filter { !$0.isEmpty }.joined(separator: "\n")
        let message = combined.isEmpty ? "Privileged command failed (exit \(exitCode))." : combined
        return .failed(exitCode: exitCode, message: message)
    }

    public enum ChildWaitProbeResult: Equatable, Sendable {
        /// `waitid(..., WNOHANG | WNOWAIT)` returned 0 with `si_pid == 0`: child is still running (unreaped, PGID pinned).
        case running
        /// `waitid(..., WNOHANG | WNOWAIT)` returned 0 with `si_pid == pid`: child exited but is unreaped (zombie, PGID pinned).
        case exitedUnreaped
        /// `waitid` returned -1 with `errno == EINTR`: retry probe.
        case eintr
        /// `waitid` returned -1 with `ECHILD` or other error: child ownership/PGID pinning can no longer be verified.
        case lostOwnership
    }

    /// Terminates a timed-out child's process group (`-pid`) ONLY while `waitid(WEXITED | WNOHANG | WNOWAIT)`
    /// confirms the leader is still unreaped (PGID pinned), preventing PID/PGID reuse mis-signaling (P0-02).
    public static func terminateTimedOutProcessGroup(
        pid: pid_t,
        termGraceNanos: UInt64,
        killGraceNanos: UInt64,
        probeUnreaped: (pid_t) -> ChildWaitProbeResult,
        sendGroupSignal: (pid_t, Int32) -> Void,
        tryReap: () -> Bool,
        scheduleBackgroundReap: () -> Void,
        sleepMicros: (useconds_t) -> Void = { usleep($0) },
        nowNanos: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    ) {
        func probeRetryingEINTR() -> ChildWaitProbeResult {
            while true {
                let res = probeUnreaped(pid)
                if res == .eintr { continue }
                return res
            }
        }

        let initialProbe = probeRetryingEINTR()
        guard initialProbe != .lostOwnership else {
            return
        }

        sendGroupSignal(-pid, SIGTERM)

        var pgidPinned = true
        if initialProbe == .running {
            let termDeadline = nowNanos() &+ termGraceNanos
            graceLoop: while nowNanos() < termDeadline {
                switch probeRetryingEINTR() {
                case .running:
                    sleepMicros(2_000)
                case .exitedUnreaped:
                    // Leader exited (zombie, unreaped so PGID is still pinned); break to SIGKILL any descendants.
                    break graceLoop
                case .lostOwnership:
                    pgidPinned = false
                    break graceLoop
                case .eintr:
                    continue
                }
            }
        }

        // Re-verify child ownership immediately before escalating to process-group SIGKILL.
        if pgidPinned {
            let preKillProbe = probeRetryingEINTR()
            if preKillProbe == .running || preKillProbe == .exitedUnreaped {
                sendGroupSignal(-pid, SIGKILL)
            } else {
                pgidPinned = false
            }
        }

        // ONLY after all process-group signaling is finished, reap the leader.
        guard pgidPinned else { return }
        var reaped = false
        let killDeadline = nowNanos() &+ killGraceNanos
        while !reaped && nowNanos() < killDeadline {
            reaped = tryReap()
            if !reaped { sleepMicros(2_000) }
        }
        if !reaped {
            scheduleBackgroundReap()
        }
    }
}
