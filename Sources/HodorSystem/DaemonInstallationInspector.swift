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

    public static func bundledHelperURL(bundleURL: URL = Bundle.main.bundleURL) -> URL {
        bundleURL.appendingPathComponent(relativeBundledHelperPath)
    }

    /// Synchronous, zero-I/O check for macOS App Translocation.
    public static func isAppTranslocated(bundleURL: URL = Bundle.main.bundleURL) -> Bool {
        bundleURL.path.contains("/AppTranslocation/")
    }

    /// Cryptographically validates the app bundle's code signature (strict + nested) and extracts the
    /// signature-bound `HodorBundledHelperSHA256` from `kSecCodeInfoPList` (P0-01).
    /// Fails closed if the signature is invalid or the sealed digest is missing/malformed.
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
        guard SecStaticCodeCheckValidity(code, validationFlags, nil) == errSecSuccess else {
            return (false, nil)
        }

        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let plist = info[kSecCodeInfoPList as String] as? [String: Any],
              let sealed = plist[sealedHelperSHA256InfoKey] as? String,
              BinaryIdentity.isValidSHA256Hex(sealed) else {
            return (true, nil)
        }

        return (true, sealed)
    }

    /// Independently validates an installed privileged helper binary (root-owned, non-group/world-writable,
    /// regular executable file inside a root-owned non-writable directory, with valid strict code signature)
    /// and returns its verified SHA-256 digest (P0-01).
    public static func validateInstalledHelper(atPath path: String = HodorConstants.binaryInstallPath) -> String? {
        guard (try? PrivilegedHelperRunner.validateHelperPath(path)) != nil else {
            return nil
        }

        let parentPath = URL(fileURLWithPath: path).deletingLastPathComponent().path
        var parentStat = stat()
        guard lstat(parentPath, &parentStat) == 0,
              (parentStat.st_mode & S_IFMT) == S_IFDIR,
              parentStat.st_uid == 0,
              (parentStat.st_mode & 0o022) == 0 else {
            return nil
        }

        var fileStat = stat()
        guard lstat(path, &fileStat) == 0,
              (fileStat.st_mode & S_IFMT) == S_IFREG,
              fileStat.st_uid == 0,
              (fileStat.st_mode & 0o022) == 0,
              access(path, X_OK) == 0 else {
            return nil
        }

        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, SecCSFlags(), &staticCode) == errSecSuccess,
              let code = staticCode,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess else {
            return nil
        }

        return BinaryIdentity.sha256Hex(atPath: path)
    }

    /// Collects current filesystem, signed-bundle, and XPC facts for deterministic state evaluation.
    /// Automatically invalidates `cachedBundledHelperHash` if the underlying file's inode/size/mtime changed.
    public static func collectFacts(
        bundleURL: URL = Bundle.main.bundleURL,
        isXPCConnected: Bool,
        snapshot: HodorStatusSnapshot?,
        cachedBundledHelperHash: CachedBundledHelperHash? = nil,
        plistPath: String = HodorConstants.plistInstallPath,
        binaryPath: String = HodorConstants.binaryInstallPath
    ) -> (facts: DaemonInstallationFacts, updatedCache: CachedBundledHelperHash?) {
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
        let installedHash: String? = installedBinaryExists ? BinaryIdentity.sha256Hex(atPath: binaryPath) : nil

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
        return (facts, updatedCache)
    }

    public static func inspect(
        bundleURL: URL = Bundle.main.bundleURL,
        isXPCConnected: Bool,
        snapshot: HodorStatusSnapshot?,
        cachedBundledHelperHash: CachedBundledHelperHash? = nil,
        plistPath: String = HodorConstants.plistInstallPath,
        binaryPath: String = HodorConstants.binaryInstallPath
    ) -> DaemonInstallationState {
        let (facts, _) = collectFacts(
            bundleURL: bundleURL,
            isXPCConnected: isXPCConnected,
            snapshot: snapshot,
            cachedBundledHelperHash: cachedBundledHelperHash,
            plistPath: plistPath,
            binaryPath: binaryPath
        )
        return DaemonInstallationEvaluator.evaluate(facts)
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
