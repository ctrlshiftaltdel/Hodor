import CryptoKit
import Darwin
import Foundation
import Testing
@testable import HodorCore
@testable import HodorSystem

@Suite("BinaryIdentity, PrivilegedHelperRunner, Locks & XPCObserverClient Tests", .serialized)
struct PrivilegedAndIdentityTests {
    private static func makeProjectTempDir(prefix: String) throws -> URL {
        let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent(".build/test-tmp", isDirectory: true)
        let dir = base.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("BinaryIdentity resolves currentExecutablePath, verifies independent multichunk SHA-256, and rejects FIFOs without blocking")
    func testBinaryIdentityPathSHA256AndFIFO() throws {
        let execPath = BinaryIdentity.currentExecutablePath()
        #expect(execPath != nil)
        #expect(execPath?.hasPrefix("/") == true)
        if let execPath {
            #expect(FileManager.default.fileExists(atPath: execPath))
        }

        let dir = try Self.makeProjectTempDir(prefix: "binid")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Empty file -> known SHA-256 of ""
        let emptyFile = dir.appendingPathComponent("empty.bin")
        try Data().write(to: emptyFile)
        #expect(
            BinaryIdentity.sha256Hex(atPath: emptyFile.path)
                == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )

        // 2. Small known string "abc"
        let abcFile = dir.appendingPathComponent("abc.txt")
        try Data("abc".utf8).write(to: abcFile)
        #expect(
            BinaryIdentity.sha256Hex(atPath: abcFile.path)
                == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )

        // 3. Multi-chunk file (> 128 KB) compared against independent CryptoKit reference digest (P2-10)
        let bigFile = dir.appendingPathComponent("big.bin")
        var bigBytes = [UInt8](repeating: 0, count: 150_000)
        for i in 0..<bigBytes.count {
            bigBytes[i] = UInt8(truncatingIfNeeded: (i &* 31 &+ 7))
        }
        let bigData = Data(bigBytes)
        try bigData.write(to: bigFile)
        let referenceHash = SHA256.hash(data: bigData).map { String(format: "%02x", $0) }.joined()
        let streamedHash = BinaryIdentity.sha256Hex(atPath: bigFile.path)
        #expect(streamedHash == referenceHash)

        // 4. Bounded FIFO test: O_NONBLOCK | O_NOFOLLOW must return nil immediately without blocking (P2-05)
        let fifoPath = dir.appendingPathComponent("test.fifo").path
        #expect(mkfifo(fifoPath, 0o600) == 0)
        let fifoStart = DispatchTime.now().uptimeNanoseconds
        let fifoHash = BinaryIdentity.sha256Hex(atPath: fifoPath)
        let fifoElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - fifoStart) / 1_000_000.0
        #expect(fifoHash == nil)
        #expect(fifoElapsedMs < 500.0)

        // 5. Atomic single-FD copy preserves exact bytes and returns matching SHA-256 (P0-01)
        let copiedFile = dir.appendingPathComponent("copied.bin")
        let copiedHash = try BinaryIdentity.copyRegularFileAtomically(
            from: bigFile.path,
            to: copiedFile.path,
            mode: 0o755
        )
        #expect(copiedHash == referenceHash)
        #expect(BinaryIdentity.sha256Hex(atPath: copiedFile.path) == referenceHash)

        // 6. Nonexistent path & directory return nil
        #expect(BinaryIdentity.sha256Hex(atPath: dir.appendingPathComponent("missing").path) == nil)
        #expect(BinaryIdentity.sha256Hex(atPath: dir.path) == nil)
    }

    @Test("PrivilegedHelperRunner validates helper path strictly including combined CRLF")
    func testPrivilegedHelperPathValidation() throws {
        let dir = try Self.makeProjectTempDir(prefix: "helper-val")
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(throws: PrivilegedHelperValidationError.notAbsolutePath) {
            _ = try PrivilegedHelperRunner.validateHelperPath("relative/helper")
        }

        // LF, CR, combined CRLF (P2-01 grapheme-cluster regression), and NUL rejected
        #expect(throws: PrivilegedHelperValidationError.containsControlCharacters) {
            _ = try PrivilegedHelperRunner.validateHelperPath("/tmp/bad\npath")
        }
        #expect(throws: PrivilegedHelperValidationError.containsControlCharacters) {
            _ = try PrivilegedHelperRunner.validateHelperPath("/tmp/bad\rpath")
        }
        #expect(throws: PrivilegedHelperValidationError.containsControlCharacters) {
            _ = try PrivilegedHelperRunner.validateHelperPath("/tmp/bad\r\npath")
        }
        #expect(throws: PrivilegedHelperValidationError.containsControlCharacters) {
            _ = try PrivilegedHelperRunner.validateHelperPath("/tmp/bad\0path")
        }

        #expect(throws: PrivilegedHelperValidationError.notRegularFile) {
            _ = try PrivilegedHelperRunner.validateHelperPath(dir.path)
        }

        let nonExec = dir.appendingPathComponent("helper-noexec")
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: nonExec)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: nonExec.path)
        #expect(throws: PrivilegedHelperValidationError.notExecutable) {
            _ = try PrivilegedHelperRunner.validateHelperPath(nonExec.path)
        }

        let validExec = dir.appendingPathComponent("helper-exec")
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: validExec)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: validExec.path)
        let validated = try PrivilegedHelperRunner.validateHelperPath(validExec.path)
        #expect(validated == validExec.path)

        let sym = dir.appendingPathComponent("helper-link")
        try FileManager.default.createSymbolicLink(atPath: sym.path, withDestinationPath: validExec.path)
        #expect(throws: PrivilegedHelperValidationError.notRegularFile) {
            _ = try PrivilegedHelperRunner.validateHelperPath(sym.path)
        }
    }

    @Test("PrivilegedHelperRunner real osascript test prevents shell injection and enforces staged SHA-256 verification")
    func testRealOsascriptInjectionAndStagedHashVerification() throws {
        let dir = try Self.makeProjectTempDir(prefix: "osascript-sec")
        defer { try? FileManager.default.removeItem(at: dir) }

        let markerFile = dir.appendingPathComponent("pwned.marker")
        let hostileDir = dir.appendingPathComponent("dir with 'single' \"double\" $(touch \(markerFile.path)) `touch \(markerFile.path)`;")
        try FileManager.default.createDirectory(at: hostileDir, withIntermediateDirectories: true)

        let ranMarker = dir.appendingPathComponent("ran.marker")
        let scriptFile = hostileDir.appendingPathComponent("com.hodor.daemon")
        let scriptBody = """
        #!/bin/sh
        /usr/bin/touch "\(ranMarker.path)"
        printf 'OK:%s' "$1"
        """
        try Data(scriptBody.utf8).write(to: scriptFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptFile.path)

        let validated = try PrivilegedHelperRunner.validateHelperPath(scriptFile.path)
        let expectedSHA = try #require(BinaryIdentity.sha256Hex(atPath: validated))

        // 1. Tampered/mismatched SHA-256 must fail with exit 75 BEFORE executing the helper (P0-01).
        let wrongSHA = String(repeating: "0", count: 64)
        let rejected = PrivilegedHelperRunner.runOsascript(
            script: PrivilegedHelperRunner.nonPrivilegedStageTestScript,
            arguments: [dir.path, validated, PrivilegedHelperSubcommand.install.rawValue, wrongSHA],
            timeoutSeconds: 10.0
        )
        if case .failed = rejected {
            // expected
        } else {
            Issue.record("Expected staged verification failure for mismatched SHA-256, got \(rejected)")
        }
        #expect(FileManager.default.fileExists(atPath: ranMarker.path) == false)
        #expect(FileManager.default.fileExists(atPath: markerFile.path) == false)

        // 2. Matching SHA-256 stages, verifies, executes cleanly, and triggers zero shell injection.
        let accepted = PrivilegedHelperRunner.runOsascript(
            script: PrivilegedHelperRunner.nonPrivilegedStageTestScript,
            arguments: [dir.path, validated, PrivilegedHelperSubcommand.install.rawValue, expectedSHA],
            timeoutSeconds: 10.0
        )
        #expect(accepted == .succeeded(stdout: "OK:install", stderr: ""))
        #expect(FileManager.default.fileExists(atPath: ranMarker.path) == true)
        #expect(FileManager.default.fileExists(atPath: markerFile.path) == false)
    }

    @Test("PrivilegedHelperRunner distinguishes cancellation (-128/-60006), denial (-60005), and multiline failures")
    func testAuthorizationErrorClassification() {
        #expect(PrivilegedHelperRunner.classifyErrorStderr("execution error: User canceled. (-128)") == .cancelled)
        #expect(PrivilegedHelperRunner.classifyErrorStderr("execution error: 用户已取消。 (-128)") == .cancelled)
        #expect(PrivilegedHelperRunner.classifyErrorStderr("execution error: Authorization was canceled. (-60006)") == .cancelled)
        #expect(PrivilegedHelperRunner.classifyErrorStderr("execution error: The authorization was denied. (-60005)") == .authorizationDenied)
        #expect(PrivilegedHelperRunner.classifyErrorStderr("execution error: Permission denied (1)") == nil)
        #expect(PrivilegedHelperRunner.classifyErrorStderr("some random output mentioning (-128) in middle of line") == nil)
        // Multiline stderr with earlier (-128) followed by final positive exit code (75) must NOT be classified as cancelled (R2-P2-03).
        #expect(
            PrivilegedHelperRunner.classifyErrorStderr("helper output: note (-128)\nexecution error: Helper failed (75)\n") == nil
        )
    }

    @Test("PrivilegedHelperRunner never reports /usr/bin/false as succeeded even when waitpid fails")
    func testProcessRunnerPropagatesFailureAndWaitErrors() {
        let normalFail = PrivilegedHelperRunner.runProcessInOwnGroup(
            executablePath: "/usr/bin/false",
            argvStrings: ["/usr/bin/false"],
            timeoutSeconds: 5.0
        )
        if case .failed(let code, _) = normalFail {
            #expect(code == 1)
        } else {
            Issue.record("Expected .failed(exitCode: 1) for /usr/bin/false, got \(normalFail)")
        }

        // Verify non-zero exit does not turn into .succeeded when SIGCHLD is ignored (ECHILD on waitpid, R2-P1-04).
        let previousHandler = signal(SIGCHLD, SIG_IGN)
        defer { _ = signal(SIGCHLD, previousHandler) }

        let ignoredSIGCHLDFail = PrivilegedHelperRunner.runProcessInOwnGroup(
            executablePath: "/usr/bin/false",
            argvStrings: ["/usr/bin/false"],
            timeoutSeconds: 5.0
        )
        if case .failed = ignoredSIGCHLDFail {
            // expected
        } else {
            Issue.record("Expected .failed when SIGCHLD is ignored and waitpid returns ECHILD, got \(ignoredSIGCHLDFail)")
        }
    }

    @Test("PrivilegedHelperRunner timeout terminates descendant processes after lock acquisition and releases held locks")
    func testOsascriptTimeoutTerminatesDescendants() throws {
        let dir = try Self.makeProjectTempDir(prefix: "timeout-pg")
        defer { try? FileManager.default.removeItem(at: dir) }

        let lockFile = dir.appendingPathComponent("child.lock")
        try Data().write(to: lockFile)
        let readyFile = dir.appendingPathComponent("child.ready")

        // Python child acquires an exclusive flock, signals readiness, then sleeps 15s.
        let holderScript = """
        import fcntl, sys, time, pathlib
        fd = open(sys.argv[1], 'r+')
        fcntl.flock(fd, fcntl.LOCK_EX)
        pathlib.Path(sys.argv[2]).write_text('ready')
        time.sleep(15)
        """
        let scriptPath = dir.appendingPathComponent("hold_lock.py")
        try Data(holderScript.utf8).write(to: scriptPath)

        let osaScript = """
        on run argv
            set pyScript to item 1 of argv
            set lockPath to item 2 of argv
            set readyPath to item 3 of argv
            do shell script "/usr/bin/python3 " & (quoted form of pyScript) & " " & (quoted form of lockPath) & " " & (quoted form of readyPath)
        end run
        """

        let start = DispatchTime.now()
        let outcome = PrivilegedHelperRunner.runOsascript(
            script: osaScript,
            arguments: [scriptPath.path, lockFile.path, readyFile.path],
            timeoutSeconds: 1.5
        )
        let elapsedSec = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000_000.0

        #expect(outcome == .timedOut)
        #expect(elapsedSec < 5.0)
        // Confirm the descendant actually acquired the lock before timeout fired (R2-P2-07).
        #expect(FileManager.default.fileExists(atPath: readyFile.path) == true)

        // Descendant MUST be dead after `.timedOut`, so acquiring exclusive flock succeeds immediately (P1-03).
        let fd = open(lockFile.path, O_RDWR | O_NONBLOCK)
        #expect(fd >= 0)
        defer { if fd >= 0 { _ = close(fd) } }
        let flockRC = flock(fd, LOCK_EX | LOCK_NB)
        #expect(flockRC == 0)
        if flockRC == 0 {
            _ = flock(fd, LOCK_UN)
        }
    }

    @Test("StateStore persistent lock directory preserves lock identity across support-directory removal")
    func testDaemonAndLifecycleLockSemantics() throws {
        let baseDir = try Self.makeProjectTempDir(prefix: "locks")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let supportDir = baseDir.appendingPathComponent("support", isDirectory: true)
        let lockDir = baseDir.appendingPathComponent("locks", isDirectory: true)
        let store = StateStore(directoryPath: supportDir.path, lockDirectoryPath: lockDir.path)

        try store.saveConfig(HodorConfig(enabled: false))

        // 1. Contested daemon.lock times out with daemonLockBusy (never fails open, P1-01).
        let heldDaemonFD = try #require(try store.acquireDaemonLock())
        defer {
            _ = flock(heldDaemonFD, LOCK_UN)
            _ = close(heldDaemonFD)
        }
        let heldLifecycleFD = try store.acquireLifecycleLock(timeoutSeconds: 0.5)
        defer {
            _ = flock(heldLifecycleFD, LOCK_UN)
            _ = close(heldLifecycleFD)
        }

        // Removing the support directory MUST NOT allow reacquiring either lock (R2-P1-01).
        try FileManager.default.removeItem(at: supportDir)
        let t0 = DispatchTime.now().uptimeNanoseconds
        #expect(throws: StateStoreError.self) {
            _ = try store.acquireDaemonLock(timeoutSeconds: 0.2)
        }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        #expect(elapsedMs >= 180.0)

        do {
            _ = try store.acquireLifecycleLock(timeoutSeconds: 0.15)
            Issue.record("Expected lifecycleLockBusy even after support directory removal")
        } catch StateStoreError.lifecycleLockBusy {
            // expected
        }

        // 2. Symlinked daemon.lock fails closed with insecurePath.
        let symDir = try Self.makeProjectTempDir(prefix: "locks-sym")
        defer { try? FileManager.default.removeItem(at: symDir) }
        let symStore = StateStore(directoryPath: symDir.path, lockDirectoryPath: symDir.path)
        try symStore.ensureLockDirectory()
        let decoy = symDir.appendingPathComponent("decoy")
        try Data().write(to: decoy)
        try FileManager.default.createSymbolicLink(atPath: symStore.lockURL.path, withDestinationPath: decoy.path)
        do {
            _ = try symStore.acquireDaemonLock(timeoutSeconds: 0.1)
            Issue.record("Expected insecurePath for symlinked daemon.lock")
        } catch StateStoreError.insecurePath {
            // expected
        }
    }

    @Test("XPCObserverClient deterministically serializes concurrent operations and discards stale-generation callbacks")
    func testXPCObserverClientConcurrentStateAndStaleCallbackRejection() throws {
        let stateLock = NSLock()
        final class Recorder: @unchecked Sendable {
            var snapshots: [HodorStatusSnapshot] = []
            var connectionTransitions: [Bool] = []
        }
        let recorder = Recorder()

        let client = XPCObserverClient(
            machServiceName: "com.hodor.test.nonexistent.\(UUID().uuidString)",
            requestTimeoutSeconds: 0.5,
            disableAutoConnectForTesting: true,
            onStatus: { snap in
                stateLock.lock()
                recorder.snapshots.append(snap)
                stateLock.unlock()
            },
            onConnectionState: { connected in
                stateLock.lock()
                recorder.connectionTransitions.append(connected)
                stateLock.unlock()
            }
        )

        let group = DispatchGroup()
        for i in 0..<24 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                if i % 3 == 0 {
                    client.reconnectNow()
                } else if i % 3 == 1 {
                    client.refreshStatus()
                } else {
                    client.disconnectAndReset()
                }
                group.leave()
            }
        }
        #expect(group.wait(timeout: .now() + 5.0) == .success)

        // Drain stateQueue deterministically and verify clean disconnected state (P2-10).
        client.disconnectAndReset()
        let resetState = client.debugStateSnapshot()
        #expect(resetState.isStarted == false)
        #expect(resetState.isConnected == false)
        #expect(resetState.hasConnection == false)

        // Restart via reconnectNow and verify stale generation payload is ignored while current generation succeeds.
        client.reconnectNow()
        let activeState = client.debugStateSnapshot()
        #expect(activeState.isStarted == true)
        let currentGen = activeState.generation

        let encoder = HodorJSONCoding.makeEncoder()
        let staleSnap = HodorStatusSnapshot(
            daemonPID: 111,
            daemonVersion: "0.9.0",
            daemonBuild: "1",
            daemonBinarySHA256: String(repeating: "a", count: 64),
            desiredEnabled: false,
            ownedByHodor: false,
            sleepDisabledActual: false,
            originalDisableSleep: nil,
            lid: .open,
            power: PowerSnapshot(onAC: true, percent: 90),
            display: .noExternal,
            thermal: .nominal,
            lowBatteryLatched: false,
            thermalLatched: false,
            lowBatteryThreshold: 15,
            recoveryBatteryThreshold: 20,
            deadline: nil,
            untilUnplug: false,
            lastError: nil
        )
        let freshSnap = HodorStatusSnapshot(
            daemonPID: 222,
            daemonVersion: HodorVersion.marketingVersion,
            daemonBuild: HodorVersion.buildNumber,
            daemonBinarySHA256: String(repeating: "b", count: 64),
            desiredEnabled: false,
            ownedByHodor: false,
            sleepDisabledActual: false,
            originalDisableSleep: nil,
            lid: .open,
            power: PowerSnapshot(onAC: true, percent: 95),
            display: .noExternal,
            thermal: .nominal,
            lowBatteryLatched: false,
            thermalLatched: false,
            lowBatteryThreshold: 15,
            recoveryBatteryThreshold: 20,
            deadline: nil,
            untilUnplug: false,
            lastError: nil
        )

        // Inject stale generation (currentGen - 1) -> must be ignored.
        client.injectStatusPayloadForTesting(try encoder.encode(staleSnap), generation: currentGen &- 1)
        #expect(client.debugStateSnapshot().isConnected == false)

        // Inject current generation -> must connect and deliver freshSnap.
        client.injectStatusPayloadForTesting(try encoder.encode(freshSnap), generation: currentGen)
        #expect(client.debugStateSnapshot().isConnected == true)

        stateLock.lock()
        let receivedPIDs = recorder.snapshots.map(\.daemonPID)
        stateLock.unlock()
        #expect(receivedPIDs == [222])

        // reconnectNow() must immediately publish disconnected before opening the new generation (P2-07).
        client.reconnectNow()
        let afterReconnect = client.debugStateSnapshot()
        #expect(afterReconnect.isConnected == false)
        #expect(afterReconnect.generation > currentGen)

        client.stop()
        let finalState = client.debugStateSnapshot()
        #expect(finalState.isStarted == false)
        #expect(finalState.isConnected == false)
        #expect(finalState.hasConnection == false)
    }

    @Test("PrivilegedHelperRunner.stagedShellCommand enforces SHA-256 staging and safe quoting (P0-01)")
    func testStagedShellCommandTrustBoundary() throws {
        let dir = try Self.makeProjectTempDir(prefix: "staged-cmd")
        defer { try? FileManager.default.removeItem(at: dir) }

        let weirdDir = dir.appendingPathComponent("App 'Name' $(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: weirdDir, withIntermediateDirectories: true)
        let helper = weirdDir.appendingPathComponent("com.hodor.daemon")
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)

        let sha = try #require(BinaryIdentity.sha256Hex(atPath: helper.path))
        let cmd = try PrivilegedHelperRunner.stagedShellCommand(
            helperPath: helper.path,
            subcommand: .install,
            expectedSHA256: sha
        )
        #expect(cmd.hasPrefix("sudo /bin/sh -eu -c "))
        #expect(cmd.contains("/var/root/hodor-stage.XXXXXX"))
        #expect(cmd.contains("shasum -a 256"))
        #expect(cmd.contains(sha))
        #expect(cmd.contains("'install'"))
        #expect(cmd.contains("'\\''Name'\\''"))

        #expect(throws: PrivilegedHelperValidationError.invalidExpectedSHA256) {
            _ = try PrivilegedHelperRunner.stagedShellCommand(
                helperPath: helper.path,
                subcommand: .install,
                expectedSHA256: "not-a-sha256"
            )
        }
    }

    @Test("StateStore coordinates new lock directory with legacy d1287fb support-directory daemon.lock (R3-P1-01)")
    func testLegacyDaemonLockMigrationExclusivity() throws {
        let baseDir = try Self.makeProjectTempDir(prefix: "legacy-lock")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let supportDir = baseDir.appendingPathComponent("support", isDirectory: true)
        let lockDir = baseDir.appendingPathComponent("locks", isDirectory: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)

        // Simulate a running d1287fb daemon holding supportDir/daemon.lock.
        let legacyLockPath = supportDir.appendingPathComponent("daemon.lock").path
        let legacyFD = open(legacyLockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o644)
        #expect(legacyFD >= 0)
        #expect(flock(legacyFD, LOCK_EX | LOCK_NB) == 0)

        let store = StateStore(directoryPath: supportDir.path, lockDirectoryPath: lockDir.path)

        // New offline lock MUST refuse while legacy lock is held, and isDaemonLockHeld() MUST report true.
        #expect(store.isDaemonLockHeld() == true)
        #expect(try store.acquireDaemonLockLease() == nil)
        #expect(throws: StateStoreError.self) {
            try store.withExclusiveOfflineLock { () }
        }

        // Release legacy lock -> new lease acquisition succeeds cleanly.
        _ = flock(legacyFD, LOCK_UN)
        _ = close(legacyFD)

        #expect(store.isDaemonLockHeld() == false)
        let lease = try #require(try store.acquireDaemonLockLease())
        #expect(store.isDaemonLockHeld() == true)
        lease.release()
        #expect(store.isDaemonLockHeld() == false)
    }

    @Test("PrivilegedHelperRunner preserves stderr tail beyond 256 KiB and enforces strict short timeouts (P2-2, P2-3)")
    func testLongStderrTailAndStrictShortTimeout() {
        // Emit (-128) early, >300 KiB of padding, and final error (75) -> must NOT classify as .cancelled.
        let script = """
        echo "early noise (-128)" >&2
        /usr/bin/python3 -c 'import sys; sys.stderr.write("x" * 320000 + "\\nexecution error: Helper failed (75)\\n")'
        exit 1
        """
        let longOutcome = PrivilegedHelperRunner.runProcessInOwnGroup(
            executablePath: "/bin/sh",
            argvStrings: ["/bin/sh", "-c", script],
            timeoutSeconds: 10.0,
            classifyAppleScriptErrors: true
        )
        if case .failed(let code, let msg) = longOutcome {
            #expect(code == 1)
            #expect(msg.contains("(75)"))
        } else {
            Issue.record("Expected .failed for >256KiB stderr ending in (75), got \(longOutcome)")
        }

        // Zero timeout returns .timedOut immediately without spawning.
        let zeroStart = DispatchTime.now().uptimeNanoseconds
        let zeroOutcome = PrivilegedHelperRunner.runProcessInOwnGroup(
            executablePath: "/bin/sleep",
            argvStrings: ["/bin/sleep", "5"],
            timeoutSeconds: 0.0
        )
        let zeroMs = Double(DispatchTime.now().uptimeNanoseconds - zeroStart) / 1_000_000.0
        #expect(zeroOutcome == .timedOut)
        #expect(zeroMs < 50.0)

        // Short 20ms timeout must not be inflated to >= 200ms.
        let shortStart = DispatchTime.now().uptimeNanoseconds
        let shortOutcome = PrivilegedHelperRunner.runProcessInOwnGroup(
            executablePath: "/bin/sleep",
            argvStrings: ["/bin/sleep", "5"],
            timeoutSeconds: 0.02
        )
        let shortMs = Double(DispatchTime.now().uptimeNanoseconds - shortStart) / 1_000_000.0
        #expect(shortOutcome == .timedOut)
        #expect(shortMs < 200.0)
    }

    @Test("XPCObserverClient delivers originating snapshot generation to onStatusWithGeneration (P2-5)")
    func testXPCObserverClientOriginatingGeneration() throws {
        let lock = NSLock()
        final class Box: @unchecked Sendable {
            var pairs: [(Int32, UInt64)] = []
        }
        let box = Box()

        let client = XPCObserverClient(
            machServiceName: "com.hodor.test.gen.\(UUID().uuidString)",
            requestTimeoutSeconds: 0.5,
            disableAutoConnectForTesting: true,
            onStatusWithGeneration: { snap, gen in
                lock.lock()
                box.pairs.append((snap.daemonPID, gen))
                lock.unlock()
            },
            onConnectionState: { _ in }
        )

        client.reconnectNow()
        let gen1 = client.currentGeneration()
        let snap1 = HodorStatusSnapshot(
            daemonPID: 333,
            daemonVersion: HodorVersion.marketingVersion,
            daemonBuild: HodorVersion.buildNumber,
            daemonBinarySHA256: String(repeating: "c", count: 64),
            desiredEnabled: false,
            ownedByHodor: false,
            sleepDisabledActual: false,
            originalDisableSleep: nil,
            lid: .open,
            power: PowerSnapshot(onAC: true, percent: 100),
            display: .noExternal,
            thermal: .nominal,
            lowBatteryLatched: false,
            thermalLatched: false,
            lowBatteryThreshold: 15,
            recoveryBatteryThreshold: 20,
            deadline: nil,
            untilUnplug: false,
            lastError: nil
        )
        let encoded = try HodorJSONCoding.makeEncoder().encode(snap1)
        client.injectStatusPayloadForTesting(encoded, generation: gen1)
        client.reconnectNow()
        let gen2 = client.currentGeneration()
        #expect(gen2 > gen1)

        lock.lock()
        let delivered = box.pairs
        lock.unlock()
        #expect(delivered.count == 1)
        #expect(delivered.first?.0 == 333)
        #expect(delivered.first?.1 == gen1)
        client.stop()
    }

    @Test("v1.0.5 P0-01: validateRootOwnedAncestorChain rejects user-owned paths and accepts root-owned system binaries")
    func testValidateRootOwnedAncestorChain() throws {
        let dir = try Self.makeProjectTempDir(prefix: "ancestor-check")
        defer { try? FileManager.default.removeItem(at: dir) }

        let userFile = dir.appendingPathComponent("helper")
        try Data("#!/bin/sh\n".utf8).write(to: userFile)
        // Project temp dir is owned by current non-root user -> must fail.
        if geteuid() != 0 {
            #expect(DaemonInstallationInspector.validateRootOwnedAncestorChain(forFilePath: userFile.path) == false)
        }
        // System binary /usr/bin/true has root-owned non-writable ancestor chain -> must pass.
        #expect(DaemonInstallationInspector.validateRootOwnedAncestorChain(forFilePath: "/usr/bin/true") == true)
    }

    @Test("v1.0.5 P0-06 & P1-08: stagedShellCommand restores umask 022, copies with -X, clears uchg, and traps signals")
    func testStagedShellCommandUmaskAndSignalTraps() throws {
        let dir = try Self.makeProjectTempDir(prefix: "stage-hardening")
        defer { try? FileManager.default.removeItem(at: dir) }

        let helper = dir.appendingPathComponent("com.hodor.daemon")
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)

        let sha = try #require(BinaryIdentity.sha256Hex(atPath: helper.path))
        let cmd = try PrivilegedHelperRunner.stagedShellCommand(
            helperPath: helper.path,
            subcommand: .install,
            expectedSHA256: sha
        )
        #expect(cmd.contains("umask 022"))
        #expect(cmd.contains("EXIT"))
        #expect(cmd.contains("HUP"))
        #expect(cmd.contains("INT"))
        #expect(cmd.contains("TERM"))
        #expect(cmd.contains("/bin/cp -X --"))
        #expect(cmd.contains("/usr/bin/chflags -R nouchg"))
    }

    @Test("v1.0.5 P0-02: terminateTimedOutProcessGroup never sends group SIGKILL after waitid ECHILD / lost ownership")
    func testTerminateTimedOutProcessGroupOwnershipSafety() {
        // Case 1: waitid returns ECHILD (.lostOwnership) during grace -> MUST NOT send SIGKILL.
        var signalsSent1: [(pid_t, Int32)] = []
        var reapCalls1 = 0
        var probeCount1 = 0
        var fakeClock1: UInt64 = 1_000_000
        PrivilegedHelperRunner.terminateTimedOutProcessGroup(
            pid: 4242,
            termGraceNanos: 100_000_000,
            killGraceNanos: 100_000_000,
            probeUnreaped: { _ in
                probeCount1 += 1
                if probeCount1 == 1 { return .running }
                if probeCount1 == 2 { return .eintr }
                return .lostOwnership
            },
            sendGroupSignal: { pgid, sig in signalsSent1.append((pgid, sig)) },
            tryReap: { reapCalls1 += 1; return true },
            scheduleBackgroundReap: { Issue.record("Unexpected background reap after lost ownership") },
            sleepMicros: { _ in fakeClock1 &+= 5_000_000 },
            nowNanos: { fakeClock1 }
        )
        #expect(signalsSent1.map(\.1) == [SIGTERM])
        #expect(reapCalls1 == 0)

        // Case 2: Normal path (.running -> .exitedUnreaped) -> SIGTERM, then SIGKILL while PGID pinned, then reap.
        var events2: [String] = []
        var probeCount2 = 0
        var fakeClock2: UInt64 = 1_000_000
        PrivilegedHelperRunner.terminateTimedOutProcessGroup(
            pid: 4243,
            termGraceNanos: 100_000_000,
            killGraceNanos: 100_000_000,
            probeUnreaped: { _ in
                probeCount2 += 1
                return probeCount2 == 1 ? .running : .exitedUnreaped
            },
            sendGroupSignal: { pgid, sig in
                events2.append("kill(\(pgid),\(sig == SIGTERM ? "TERM" : "KILL"))")
            },
            tryReap: {
                events2.append("reap")
                return true
            },
            scheduleBackgroundReap: { Issue.record("Unexpected background reap when tryReap succeeded") },
            sleepMicros: { _ in fakeClock2 &+= 5_000_000 },
            nowNanos: { fakeClock2 }
        )
        #expect(events2 == ["kill(-4243,TERM)", "kill(-4243,KILL)", "reap"])
    }

    @Test("v1.0.5 P0-01: ad-hoc verifyInstalledHelperIdentity enforces main-bundle sealed SHA-256 and fails closed on missing/invalid/mismatched digests")
    func testAdHocInstalledHelperIdentityRequiresMatchingSHA256() throws {
        let dir = try Self.makeProjectTempDir(prefix: "adhoc-id")
        defer { try? FileManager.default.removeItem(at: dir) }

        let binA = dir.appendingPathComponent("helperA")
        let binB = dir.appendingPathComponent("helperB")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: binA.path)
        try FileManager.default.copyItem(atPath: "/usr/bin/false", toPath: binB.path)

        let signA = PrivilegedHelperRunner.runProcessInOwnGroup(
            executablePath: "/usr/bin/codesign",
            argvStrings: ["/usr/bin/codesign", "-f", "-s", "-", "-i", HodorConstants.launchDaemonLabel, binA.path],
            timeoutSeconds: 10.0
        )
        let signB = PrivilegedHelperRunner.runProcessInOwnGroup(
            executablePath: "/usr/bin/codesign",
            argvStrings: ["/usr/bin/codesign", "-f", "-s", "-", "-i", HodorConstants.launchDaemonLabel, binB.path],
            timeoutSeconds: 10.0
        )
        guard case .succeeded = signA, case .succeeded = signB else {
            Issue.record("Failed to ad-hoc sign test binaries: \(signA) / \(signB)")
            return
        }

        let shaA = try #require(BinaryIdentity.sha256Hex(atPath: binA.path))
        let shaB = try #require(BinaryIdentity.sha256Hex(atPath: binB.path))
        #expect(shaA != shaB)

        // 1. Default production provider (Bundle.main in test runner has no valid sealed HodorBundledHelperSHA256) -> fails closed.
        #expect(DaemonInstallationInspector.verifyInstalledHelperIdentity(atPath: binA.path, teamID: nil) == nil)
        // 2. Main bundle signature invalid -> rejected even if digest matches.
        #expect(DaemonInstallationInspector.verifyInstalledHelperIdentity(atPath: binA.path, teamID: nil, mainBundleSealedDigestProvider: { (false, shaA) }) == nil)
        // 3. Main bundle sealed digest missing or malformed -> rejected.
        #expect(DaemonInstallationInspector.verifyInstalledHelperIdentity(atPath: binA.path, teamID: nil, mainBundleSealedDigestProvider: { (true, nil) }) == nil)
        #expect(DaemonInstallationInspector.verifyInstalledHelperIdentity(atPath: binA.path, teamID: nil, mainBundleSealedDigestProvider: { (true, "not-a-sha256") }) == nil)
        // 4. Same identifier, different content (main bundle sealed shaA, installed binary is binB) -> rejected.
        #expect(DaemonInstallationInspector.verifyInstalledHelperIdentity(atPath: binB.path, teamID: nil, mainBundleSealedDigestProvider: { (true, shaA) }) == nil)
        // 5. Valid main bundle signature + matching sealed SHA-256 -> accepted.
        #expect(DaemonInstallationInspector.verifyInstalledHelperIdentity(atPath: binA.path, teamID: nil, mainBundleSealedDigestProvider: { (true, shaA) }) == shaA)
    }
}
