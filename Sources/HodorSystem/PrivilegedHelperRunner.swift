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

    /// Static shell bootstrap executed as root: stages the helper into a root-only `0700` directory
    /// under `/var/root`, verifies its SHA-256 against `$3`, and executes ONLY the root-owned staged copy.
    /// Untrusted paths are passed solely as positional parameters (`$1`, `$2`, `$3`).
    private static let rootStageBootstrapShell = """
    umask 077
    stage_dir=$(/usr/bin/mktemp -d /var/root/hodor-stage.XXXXXX) || exit 71
    trap '/bin/rm -rf -- "$stage_dir"' EXIT
    [ -f "$1" ] && [ ! -L "$1" ] || exit 72
    /bin/cp -p -- "$1" "$stage_dir/helper" || exit 73
    /usr/sbin/chown 0:0 "$stage_dir/helper" && /bin/chmod 0700 "$stage_dir/helper" || exit 74
    actual=$(/usr/bin/shasum -a 256 -- "$stage_dir/helper" | /usr/bin/awk '{print $1}') || exit 75
    if [ "$actual" != "$3" ]; then
        echo "Helper integrity verification failed" >&2
        exit 75
    fi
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
        set bootstrapShell to "umask 077; stage_dir=$(/usr/bin/mktemp -d \\"$1/hodor-stage.XXXXXX\\") || exit 71; trap '/bin/rm -rf -- \\"$stage_dir\\"' EXIT; [ -f \\"$2\\" ] && [ ! -L \\"$2\\" ] || exit 72; /bin/cp -p -- \\"$2\\" \\"$stage_dir/helper\\" || exit 73; /bin/chmod 0700 \\"$stage_dir/helper\\" || exit 74; actual=$(/usr/bin/shasum -a 256 -- \\"$stage_dir/helper\\" | /usr/bin/awk '{print $1}') || exit 75; if [ \\"$actual\\" != \\"$4\\" ]; then echo 'Helper integrity verification failed' >&2; exit 75; fi; \\"$stage_dir/helper\\" \\"$3\\""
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
    /// concurrent stdout/stderr draining and monotonic timeout (`SIGTERM` -> 200ms -> `SIGKILL` to `-pgid`).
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

    /// Low-level `posix_spawn` runner that places the child in its own process group (`pgid = pid`)
    /// so timeout termination signals the entire process tree cleanly, and explicitly propagates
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

        let devNull = open("/dev/null", O_RDONLY)
        guard devNull >= 0 else {
            _ = close(stdoutPipe[0]); _ = close(stdoutPipe[1])
            _ = close(stderrPipe[0]); _ = close(stderrPipe[1])
            return .failed(exitCode: -1, message: "Failed to open /dev/null (errno=\(errno))")
        }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        posix_spawn_file_actions_adddup2(&fileActions, devNull, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, stdoutPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, stderrPipe[1], STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, devNull)
        posix_spawn_file_actions_addclose(&fileActions, stdoutPipe[0])
        posix_spawn_file_actions_addclose(&fileActions, stdoutPipe[1])
        posix_spawn_file_actions_addclose(&fileActions, stderrPipe[0])
        posix_spawn_file_actions_addclose(&fileActions, stderrPipe[1])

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

        let stdoutReadFD = stdoutPipe[0]
        let stderrReadFD = stderrPipe[0]

        let drainGroup = DispatchGroup()
        let stdoutCollector = StreamCollector(maxBytes: maxCapturedBytesPerStream, keepTail: false)
        // Keep the trailing 256 KiB of stderr so authoritative final-line AppleScript error codes are never truncated.
        let stderrCollector = StreamCollector(maxBytes: maxCapturedBytesPerStream, keepTail: true)

        drainGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stdoutCollector.drain(fd: stdoutReadFD)
            drainGroup.leave()
        }

        drainGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stderrCollector.drain(fd: stderrReadFD)
            drainGroup.leave()
        }

        let spawnedPID = pid
        let exitSemaphore = DispatchSemaphore(value: 0)
        let statusBox = WaitStatusBox()
        DispatchQueue.global(qos: .userInitiated).async {
            var wstatus: Int32 = 0
            var waitRC: pid_t = -1
            var waitErrno: Int32 = 0
            while true {
                let r = waitpid(spawnedPID, &wstatus, 0)
                if r < 0 && errno == EINTR { continue }
                waitRC = r
                waitErrno = (r < 0) ? errno : 0
                break
            }
            statusBox.set(waitRC: waitRC, status: wstatus, waitErrno: waitErrno)
            exitSemaphore.signal()
        }

        if exitSemaphore.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            // Signal the entire process group (-spawnedPID), not just the leader.
            _ = kill(-spawnedPID, SIGTERM)
            let termGrace = min(0.2, max(0.01, timeoutSeconds * 0.5))
            if exitSemaphore.wait(timeout: .now() + termGrace) == .timedOut {
                _ = kill(-spawnedPID, SIGKILL)
                _ = exitSemaphore.wait(timeout: .now() + min(1.0, max(0.05, timeoutSeconds)))
            }
            // Wait briefly for any remaining process-group members to exit so locks/pipes close.
            let pgWaitNanos = UInt64(min(1.0, max(0.05, timeoutSeconds)) * 1_000_000_000)
            let pgDeadline = DispatchTime.now().uptimeNanoseconds &+ pgWaitNanos
            while kill(-spawnedPID, 0) == 0 && DispatchTime.now().uptimeNanoseconds < pgDeadline {
                _ = kill(-spawnedPID, SIGKILL)
                usleep(10_000)
            }
            _ = drainGroup.wait(timeout: .now() + min(1.0, max(0.05, timeoutSeconds)))
            return .timedOut
        }

        _ = drainGroup.wait(timeout: .now() + .seconds(2))

        let waitResult = statusBox.get()
        let stdoutStr = stdoutCollector.stringValue().trimmingCharacters(in: .whitespacesAndNewlines)
        let stderrStr = stderrCollector.stringValue().trimmingCharacters(in: .whitespacesAndNewlines)

        guard waitResult.waitRC == spawnedPID else {
            let errDesc = waitResult.waitErrno != 0
                ? "\(String(cString: strerror(waitResult.waitErrno))) (errno=\(waitResult.waitErrno))"
                : "unexpected waitpid return \(waitResult.waitRC)"
            return .failed(exitCode: -1, message: "Failed to collect child exit status: \(errDesc)")
        }

        let wstatus = waitResult.status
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
}

private final class WaitStatusBox: @unchecked Sendable {
    private let lock = NSLock()
    private var waitRC: pid_t = -1
    private var status: Int32 = 0
    private var waitErrno: Int32 = 0

    func set(waitRC: pid_t, status: Int32, waitErrno: Int32) {
        lock.lock()
        self.waitRC = waitRC
        self.status = status
        self.waitErrno = waitErrno
        lock.unlock()
    }

    func get() -> (waitRC: pid_t, status: Int32, waitErrno: Int32) {
        lock.lock()
        let copy = (waitRC, status, waitErrno)
        lock.unlock()
        return copy
    }
}

private final class StreamCollector: @unchecked Sendable {
    private let maxBytes: Int
    private let keepTail: Bool
    private let lock = NSLock()
    private var buffer = Data()

    init(maxBytes: Int, keepTail: Bool = false) {
        self.maxBytes = maxBytes
        self.keepTail = keepTail
    }

    func drain(fd: Int32) {
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            lock.lock()
            if keepTail {
                buffer.append(chunk, count: n)
                if buffer.count > maxBytes {
                    buffer.removeFirst(buffer.count - maxBytes)
                }
            } else {
                let remaining = maxBytes - buffer.count
                if remaining > 0 {
                    buffer.append(chunk, count: min(n, remaining))
                }
            }
            lock.unlock()
        }
        _ = close(fd)
    }

    func stringValue() -> String {
        lock.lock()
        let copy = buffer
        lock.unlock()
        return String(decoding: copy, as: UTF8.self)
    }
}
