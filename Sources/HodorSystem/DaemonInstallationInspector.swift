import Darwin
import Foundation
import HodorCore
import Security

public struct CachedBundledHelperHash: Sendable, Equatable {
    public let path: String
    public let fileIdentity: FileStatIdentity
    public let sha256: String

    public init(path: String, fileIdentity: FileStatIdentity, sha256: String) {
        self.path = path
        self.fileIdentity = fileIdentity
        self.sha256 = sha256
    }
}

public enum DaemonInstallationInspector {
    public static let relativeBundledHelperPath = "Contents/Helpers/com.hodor.daemon"
    public static let sealedHelperSHA256InfoKey = "HodorBundledHelperSHA256"

    private struct SelfSigningIdentity {
        let designatedRequirement: SecRequirement
        let cdhash: Data
        let teamID: String?
        let identifier: String?
    }

    public static func bundledHelperURL(bundleURL: URL = Bundle.main.bundleURL) -> URL {
        bundleURL.appendingPathComponent(relativeBundledHelperPath)
    }

    /// Synchronous, zero-I/O check for macOS App Translocation.
    public static func isAppTranslocated(bundleURL: URL = Bundle.main.bundleURL) -> Bool {
        bundleURL.path.contains("/AppTranslocation/")
    }

    /// Extracts the running process's code signing identity (`SecCodeCopySelf`) including its
    /// Designated Requirement, CDHash (`kSecCodeInfoUnique`), Team ID, and signing identifier (P0-01).
    private static func currentProcessSigningIdentity() -> SelfSigningIdentity? {
        var selfCode: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &selfCode) == errSecSuccess,
              let code = selfCode,
              SecCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess else {
            return nil
        }

        var selfStatic: SecStaticCode?
        guard SecCodeCopyStaticCode(code, SecCSFlags(), &selfStatic) == errSecSuccess,
              let staticCode = selfStatic else {
            return nil
        }

        var designatedReq: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(staticCode, SecCSFlags(), &designatedReq) == errSecSuccess,
              let req = designatedReq else {
            return nil
        }

        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let cdhash = info[kSecCodeInfoUnique as String] as? Data,
              !cdhash.isEmpty else {
            return nil
        }

        let rawTeam = (info[kSecCodeInfoTeamIdentifier as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let teamID = (rawTeam?.isEmpty == false) ? rawTeam : nil
        let identifier = info[kSecCodeInfoIdentifier as String] as? String
        return SelfSigningIdentity(
            designatedRequirement: req,
            cdhash: cdhash,
            teamID: teamID,
            identifier: identifier
        )
    }

    private static func makeRequirement(string: String) -> SecRequirement? {
        var req: SecRequirement?
        guard SecRequirementCreateWithString(string as CFString, SecCSFlags(), &req) == errSecSuccess else {
            return nil
        }
        return req
    }

    /// Validates that every ancestor directory of `path` (from `/` down to its immediate parent)
    /// is a real directory (not a symlink via `lstat`), owned by root (`st_uid == 0`), and not
    /// group- or world-writable (`(st_mode & 0o022) == 0`) (P0-01).
    public static func validateRootOwnedAncestorChain(forFilePath path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        let components = standardized.split(separator: "/").map(String.init)
        guard components.count >= 1 else { return false }

        // Check `/` first, then every parent directory component excluding the final filename.
        var current = "/"
        var rootStat = stat()
        guard lstat(current, &rootStat) == 0,
              (rootStat.st_mode & S_IFMT) == S_IFDIR,
              rootStat.st_uid == 0,
              (rootStat.st_mode & 0o022) == 0 else {
            return false
        }

        if components.count > 1 {
            for component in components.dropLast() {
                current = (current == "/") ? "/\(component)" : "\(current)/\(component)"
                var dirStat = stat()
                guard lstat(current, &dirStat) == 0,
                      (dirStat.st_mode & S_IFMT) == S_IFDIR,
                      dirStat.st_uid == 0,
                      (dirStat.st_mode & 0o022) == 0 else {
                    return false
                }
            }
        }
        return true
    }

    /// Cryptographically validates the app bundle's code signature (strict + nested + all architectures)
    /// bound to the running process's `SecCodeCopySelf` identity (Designated Requirement + CDHash, plus
    /// Team ID + Bundle ID for Developer ID builds) and extracts the signature-bound `HodorBundledHelperSHA256`
    /// from `kSecCodeInfoPList` (P0-01). Fails closed if the signature, binding, or sealed digest is invalid.
    public static func verifyBundleSignatureAndSealedHelperSHA256(
        bundleURL: URL = Bundle.main.bundleURL
    ) -> (signatureValid: Bool, sealedSHA256: String?) {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, SecCSFlags(), &staticCode) == errSecSuccess,
              let code = staticCode else {
            return (false, nil)
        }

        let validationFlags = SecCSFlags(
            rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate
        )
        let isMainBundle = bundleURL.resolvingSymlinksInPath().standardizedFileURL.path == Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
        let selfIdentity = currentProcessSigningIdentity()

        if isMainBundle {
            guard let selfIdentity else {
                return (false, nil)
            }
            guard SecStaticCodeCheckValidity(code, validationFlags, selfIdentity.designatedRequirement) == errSecSuccess else {
                return (false, nil)
            }
            if let teamID = selfIdentity.teamID {
                let expectedBundleID = selfIdentity.identifier ?? "com.hodor.app"
                let reqString = "anchor apple generic and identifier \"\(expectedBundleID)\" and certificate leaf[subject.OU] = \"\(teamID)\""
                guard let teamReq = makeRequirement(string: reqString),
                      SecStaticCodeCheckValidity(code, validationFlags, teamReq) == errSecSuccess else {
                    return (false, nil)
                }
            }
        } else {
            let reqString: String
            if let teamID = selfIdentity?.teamID {
                reqString = "anchor apple generic and identifier \"com.hodor.app\" and certificate leaf[subject.OU] = \"\(teamID)\""
            } else {
                reqString = "identifier \"com.hodor.app\""
            }
            guard let req = makeRequirement(string: reqString),
                  SecStaticCodeCheckValidity(code, validationFlags, req) == errSecSuccess else {
                return (false, nil)
            }
        }

        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any] else {
            return (false, nil)
        }

        if isMainBundle {
            guard let selfIdentity,
                  let diskCDHash = info[kSecCodeInfoUnique as String] as? Data,
                  diskCDHash == selfIdentity.cdhash else {
                return (false, nil)
            }
        }

        guard let plist = info[kSecCodeInfoPList as String] as? [String: Any],
              let sealed = plist[sealedHelperSHA256InfoKey] as? String,
              BinaryIdentity.isValidSHA256Hex(sealed) else {
            return (true, nil)
        }

        return (true, sealed)
    }

    /// Independently validates an installed privileged helper binary (root-owned, non-group/world-writable,
    /// regular executable file whose entire ancestor directory chain is root-owned, non-writable, and
    /// symlink-free, with valid all-architecture strict code signature bound to our signing identity)
    /// and returns its verified SHA-256 digest (P0-01).
    ///
    /// - Developer ID builds (`teamID != nil`): verifies Apple generic anchor, identifier, and matching Team ID.
    /// - Ad-hoc builds (`teamID == nil`): ALWAYS requires the installed helper's SHA-256 to match the
    ///   running app bundle's signature-sealed `HodorBundledHelperSHA256` (fail-closed if unavailable or mismatched).
    public static func validateInstalledHelper(
        atPath path: String = HodorConstants.binaryInstallPath
    ) -> String? {
        guard (try? PrivilegedHelperRunner.validateHelperPath(path)) != nil else {
            return nil
        }

        let normalizedPath = URL(fileURLWithPath: path).standardizedFileURL.path
        guard validateRootOwnedAncestorChain(forFilePath: normalizedPath) else {
            return nil
        }

        var fileStat = stat()
        guard lstat(normalizedPath, &fileStat) == 0,
              (fileStat.st_mode & S_IFMT) == S_IFREG,
              fileStat.st_uid == 0,
              (fileStat.st_mode & 0o022) == 0,
              access(normalizedPath, X_OK) == 0 else {
            return nil
        }

        guard let selfIdentity = currentProcessSigningIdentity() else {
            return nil
        }

        return verifyInstalledHelperIdentity(
            atPath: normalizedPath,
            teamID: selfIdentity.teamID,
            mainBundleSealedDigestProvider: {
                verifyBundleSignatureAndSealedHelperSHA256(bundleURL: Bundle.main.bundleURL)
            }
        )
    }

    /// Cryptographically verifies a helper binary's code signature and (for ad-hoc builds without a Team ID)
    /// enforces exact SHA-256 binding against the running main bundle's signature-sealed digest (P0-01).
    internal static func verifyInstalledHelperIdentity(
        atPath path: String,
        teamID: String?,
        mainBundleSealedDigestProvider: () -> (signatureValid: Bool, sealedSHA256: String?) = {
            verifyBundleSignatureAndSealedHelperSHA256(bundleURL: Bundle.main.bundleURL)
        }
    ) -> String? {
        let requirementString: String
        let expectedSealedAdHocSHA: String?
        if let teamID, !teamID.isEmpty {
            requirementString = "anchor apple generic and identifier \"\(HodorConstants.launchDaemonLabel)\" and certificate leaf[subject.OU] = \"\(teamID)\""
            expectedSealedAdHocSHA = nil
        } else {
            let (sigValid, sealed) = mainBundleSealedDigestProvider()
            guard sigValid, let sealed, BinaryIdentity.isValidSHA256Hex(sealed) else {
                return nil
            }
            expectedSealedAdHocSHA = sealed
            requirementString = "identifier \"\(HodorConstants.launchDaemonLabel)\""
        }
        guard let requirement = makeRequirement(string: requirementString) else {
            return nil
        }

        var staticCode: SecStaticCode?
        let validationFlags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, SecCSFlags(), &staticCode) == errSecSuccess,
              let code = staticCode,
              SecStaticCodeCheckValidity(code, validationFlags, requirement) == errSecSuccess else {
            return nil
        }

        guard let actualSHA = BinaryIdentity.sha256Hex(atPath: path) else {
            return nil
        }
        if let expectedSealedAdHocSHA {
            guard actualSHA == expectedSealedAdHocSHA else {
                return nil
            }
        }
        return actualSHA
    }

    /// Collects current filesystem, signed-bundle, and XPC facts for deterministic state evaluation.
    /// Automatically invalidates cached bundled/installed helper hashes when `(fileIdentity, sha256)` changes (P1-12).
    public static func collectFacts(
        bundleURL: URL = Bundle.main.bundleURL,
        isXPCConnected: Bool,
        snapshot: HodorStatusSnapshot?,
        cachedBundledHelperHash: CachedBundledHelperHash? = nil,
        cachedInstalledBinaryHash: CachedBundledHelperHash? = nil,
        plistPath: String = HodorConstants.plistInstallPath,
        binaryPath: String = HodorConstants.binaryInstallPath
    ) -> (
        facts: DaemonInstallationFacts,
        updatedCache: CachedBundledHelperHash?,
        updatedInstalledCache: CachedBundledHelperHash?
    ) {
        let helperURL = bundledHelperURL(bundleURL: bundleURL)
        let helperPath = helperURL.path
        let bundledHelperExists = isRegularExecutableFile(atPath: helperPath)
        let (signatureValid, sealedHash) = verifyBundleSignatureAndSealedHelperSHA256(bundleURL: bundleURL)

        var updatedCache: CachedBundledHelperHash?
        let bundledHash: String? = {
            guard bundledHelperExists,
                  let identity = BinaryIdentity.regularFileIdentity(atPath: helperPath) else {
                return nil
            }
            if let cached = cachedBundledHelperHash,
               cached.path == helperPath,
               cached.fileIdentity == identity {
                updatedCache = cached
                return cached.sha256
            }
            guard let computed = BinaryIdentity.sha256Hex(atPath: helperPath) else {
                return nil
            }
            updatedCache = CachedBundledHelperHash(path: helperPath, fileIdentity: identity, sha256: computed)
            return computed
        }()

        let installedPlistExists = isRegularFile(atPath: plistPath)
        let installedBinaryExists = isRegularExecutableFile(atPath: binaryPath)

        var updatedInstalledCache: CachedBundledHelperHash?
        let installedHash: String? = {
            guard installedBinaryExists,
                  let identity = BinaryIdentity.regularFileIdentity(atPath: binaryPath) else {
                return nil
            }
            if let cached = cachedInstalledBinaryHash,
               cached.path == binaryPath,
               cached.fileIdentity == identity {
                updatedInstalledCache = cached
                return cached.sha256
            }
            guard let computed = BinaryIdentity.sha256Hex(atPath: binaryPath) else {
                return nil
            }
            updatedInstalledCache = CachedBundledHelperHash(path: binaryPath, fileIdentity: identity, sha256: computed)
            return computed
        }()

        let facts = DaemonInstallationFacts(
            appBundlePath: bundleURL.path,
            bundledHelperExists: bundledHelperExists,
            bundleSignatureValid: signatureValid,
            bundledVersion: HodorVersion.marketingVersion,
            bundledBuild: HodorVersion.buildNumber,
            bundledHelperSHA256: bundledHash,
            sealedBundledHelperSHA256: sealedHash,
            installedPlistExists: installedPlistExists,
            installedBinaryExists: installedBinaryExists,
            installedBinarySHA256: installedHash,
            isXPCConnected: isXPCConnected,
            runningDaemonVersion: snapshot?.daemonVersion,
            runningDaemonBuild: snapshot?.daemonBuild,
            runningDaemonSHA256: snapshot?.daemonBinarySHA256
        )
        return (facts, updatedCache, updatedInstalledCache)
    }

    public static func inspect(
        bundleURL: URL = Bundle.main.bundleURL,
        isXPCConnected: Bool,
        snapshot: HodorStatusSnapshot?,
        cachedBundledHelperHash: CachedBundledHelperHash? = nil,
        cachedInstalledBinaryHash: CachedBundledHelperHash? = nil,
        plistPath: String = HodorConstants.plistInstallPath,
        binaryPath: String = HodorConstants.binaryInstallPath
    ) -> DaemonInstallationState {
        let result = collectFacts(
            bundleURL: bundleURL,
            isXPCConnected: isXPCConnected,
            snapshot: snapshot,
            cachedBundledHelperHash: cachedBundledHelperHash,
            cachedInstalledBinaryHash: cachedInstalledBinaryHash,
            plistPath: plistPath,
            binaryPath: binaryPath
        )
        return DaemonInstallationEvaluator.evaluate(result.facts)
    }

    private static func isRegularFile(atPath path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFREG
    }

    private static func isRegularExecutableFile(atPath path: String) -> Bool {
        guard isRegularFile(atPath: path) else { return false }
        return access(path, X_OK) == 0
    }
}
