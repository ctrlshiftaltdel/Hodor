import Darwin
import Foundation
import HodorCore
import os

public enum HodorConstants {
    public static let subsystem = "com.hodor.daemon"
    public static let launchDaemonLabel = "com.hodor.daemon"
    public static let machServiceName = "com.hodor.daemon.xpc"
    public static let binaryInstallPath = "/Library/PrivilegedHelperTools/com.hodor.daemon"
    public static let plistInstallPath = "/Library/LaunchDaemons/com.hodor.daemon.plist"
    public static let cliSymlinkPath = "/usr/local/bin/hodor"
    public static let defaultSupportDirectory = "/Library/Application Support/Hodor"
    public static let defaultLockDirectory = "/private/var/run/hodor"
}

public enum HodorLog {
    public static let daemon = Logger(subsystem: HodorConstants.subsystem, category: "daemon")
    public static let power = Logger(subsystem: HodorConstants.subsystem, category: "power")
    public static let pmset = Logger(subsystem: HodorConstants.subsystem, category: "pmset")
    public static let store = Logger(subsystem: HodorConstants.subsystem, category: "store")
    public static let xpc = Logger(subsystem: HodorConstants.subsystem, category: "xpc")
}

public enum SystemInfo {
    /// Returns a unique identifier for the current macOS boot session (`kern.bootsessionuuid`),
    /// falling back to `boot:<kern.boottime>` if the UUID sysctl is unavailable.
    /// Returns `nil` if neither sysctl provides a valid boot identifier (never fabricates `"boot:0"`).
    public static func currentBootSessionID() -> String? {
        var size: size_t = 0
        if sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 {
            var buf = [CChar](repeating: 0, count: size)
            if sysctlbyname("kern.bootsessionuuid", &buf, &size, nil, 0) == 0 {
                let uuid = String(decoding: buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !uuid.isEmpty {
                    return uuid
                }
            }
        }
        let bootTime = currentBootTime()
        guard bootTime > 0 else { return nil }
        return "boot:\(bootTime)"
    }

    public static func currentBootTime() -> Int64 {
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        let rc = sysctl(&mib, UInt32(mib.count), &tv, &size, nil, 0)
        guard rc == 0, tv.tv_sec > 0 else { return 0 }
        return Int64(tv.tv_sec)
    }

    public static var isRoot: Bool {
        geteuid() == 0
    }

    /// Reads current macOS thermal state. Unknown future states map conservatively to `.serious` (P0-07).
    public static func currentThermalLevel() -> ThermalLevel {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        @unknown default: return .serious
        }
    }

    /// Reentrant, fail-closed administrator group check (uid == 0 or member of `admin` gid 80) (P1-07, P1-R3-12).
    public static func isAuthorizedAdmin(uid: uid_t) -> Bool {
        if uid == 0 { return true }

        let adminGID: gid_t = 80
        var bufLen = sysconf(_SC_GETPW_R_SIZE_MAX)
        if bufLen <= 0 { bufLen = 4096 }
        var buf = [CChar](repeating: 0, count: bufLen)

        return buf.withUnsafeMutableBufferPointer { bufPtr -> Bool in
            guard let baseAddress = bufPtr.baseAddress else { return false }
            var pwd = passwd()
            var pwdPtr: UnsafeMutablePointer<passwd>?
            let rc = getpwuid_r(uid, &pwd, baseAddress, bufPtr.count, &pwdPtr)
            guard rc == 0, pwdPtr != nil, let namePtr = pwd.pw_name else {
                return false
            }
            // Compare native unsigned `gid_t` first; use bitPattern for C `int` GID representation
            // so accounts like `nobody` (gid 4294967294 / -2) never trap on Int32 conversion (P1-R3-12).
            if pwd.pw_gid == adminGID { return true }
            let baseGID = Int32(bitPattern: pwd.pw_gid)
            let targetAdminInt32 = Int32(bitPattern: adminGID)

            var ngroups: Int32 = 32
            var groups = [Int32](repeating: 0, count: Int(ngroups))
            var res = getgrouplist(namePtr, baseGID, &groups, &ngroups)
            if res == -1 {
                guard ngroups > 0, ngroups <= 1024 else { return false }
                groups = [Int32](repeating: 0, count: Int(ngroups))
                res = getgrouplist(namePtr, baseGID, &groups, &ngroups)
                // Fail closed if second getgrouplist also fails or truncates (P1-07).
                guard res >= 0 else { return false }
            }
            guard ngroups > 0 else { return false }
            return groups.prefix(Int(ngroups)).contains(targetAdminInt32)
        }
    }
}
