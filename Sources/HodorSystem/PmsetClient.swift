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

    @discardableResult
    private func run(_ args: [String], deadline: DispatchTime) throws -> String {
        let start = DispatchTime.now()
        guard start < deadline else {
            throw PmsetError.timedOut(args: args, seconds: 0)
        }
        let budgetSeconds = Double(deadline.uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000_000.0

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = args

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let doneSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            doneSemaphore.signal()
        }

        do {
            try process.run()
        } catch {
            throw PmsetError.launchFailed(error.localizedDescription)
        }

        let ioGroup = DispatchGroup()
        let outBox = DataBox()
        let errBox = DataBox()

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.set(stdoutPipe.fileHandleForReading.readDataToEndOfFile())
            ioGroup.leave()
        }

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.set(stderrPipe.fileHandleForReading.readDataToEndOfFile())
            ioGroup.leave()
        }

        // Single absolute monotonic deadline governs termination wait AND pipe drain without extra post-deadline waits (P1-R4-09).
        let waitResult = doneSemaphore.wait(timeout: deadline)
        if waitResult == .timedOut {
            let pid = process.processIdentifier
            process.terminate()
            if pid > 0 {
                kill(pid, SIGKILL)
            }
            throw PmsetError.timedOut(args: args, seconds: budgetSeconds)
        }

        guard ioGroup.wait(timeout: deadline) == .success else {
            throw PmsetError.timedOut(args: args, seconds: budgetSeconds)
        }
        let stdoutStr = String(data: outBox.get(), encoding: .utf8) ?? ""
        let stderrStr = String(data: errBox.get(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw PmsetError.nonZeroExit(args: args, code: process.terminationStatus, stderr: stderrStr)
        }

        return stdoutStr
    }
}

private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    func set(_ data: Data) {
        lock.lock()
        storage = data
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
