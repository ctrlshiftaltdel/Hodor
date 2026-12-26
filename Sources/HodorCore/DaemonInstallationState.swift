import Foundation

public enum DaemonInstallationState: Sendable, Equatable {
    case inspecting
    case appTranslocated
    case helperMissingInBundle
    case identityUnverifiable(reason: String)
    case notInstalled
    case installedNotRunning(incompleteInstall: Bool)
    case upgradeRequired(installedVersion: String?, bundledVersion: String)
    case downgradeAvailable(installedVersion: String, bundledVersion: String)
    case reinstallRequired(version: String)
    case running
}

public struct DaemonInstallationFacts: Sendable, Equatable {
    public let appBundlePath: String
    public let bundledHelperExists: Bool
    public let bundleSignatureValid: Bool
    public let bundledVersion: String
    public let bundledBuild: String
    public let bundledHelperSHA256: String?
    public let sealedBundledHelperSHA256: String?
    public let installedPlistExists: Bool
    public let installedBinaryExists: Bool
    public let installedBinarySHA256: String?
    public let isXPCConnected: Bool
    public let runningDaemonVersion: String?
    public let runningDaemonBuild: String?
    public let runningDaemonSHA256: String?

    public init(
        appBundlePath: String,
        bundledHelperExists: Bool,
        bundleSignatureValid: Bool = true,
        bundledVersion: String = HodorVersion.marketingVersion,
        bundledBuild: String = HodorVersion.buildNumber,
        bundledHelperSHA256: String? = nil,
        sealedBundledHelperSHA256: String? = nil,
        installedPlistExists: Bool,
        installedBinaryExists: Bool,
        installedBinarySHA256: String? = nil,
        isXPCConnected: Bool,
        runningDaemonVersion: String? = nil,
        runningDaemonBuild: String? = nil,
        runningDaemonSHA256: String? = nil
    ) {
        self.appBundlePath = appBundlePath
        self.bundledHelperExists = bundledHelperExists
        self.bundleSignatureValid = bundleSignatureValid
        self.bundledVersion = bundledVersion
        self.bundledBuild = bundledBuild
        self.bundledHelperSHA256 = bundledHelperSHA256
        self.sealedBundledHelperSHA256 = sealedBundledHelperSHA256
        self.installedPlistExists = installedPlistExists
        self.installedBinaryExists = installedBinaryExists
        self.installedBinarySHA256 = installedBinarySHA256
        self.isXPCConnected = isXPCConnected
        self.runningDaemonVersion = runningDaemonVersion
        self.runningDaemonBuild = runningDaemonBuild
        self.runningDaemonSHA256 = runningDaemonSHA256
    }
}

public enum DaemonInstallationEvaluator {
    /// Deterministic, fail-closed evaluation of daemon installation, upgrade, downgrade, and identity state.
    public static func evaluate(_ facts: DaemonInstallationFacts) -> DaemonInstallationState {
        if facts.appBundlePath.contains("/AppTranslocation/") {
            return .appTranslocated
        }
        if !facts.bundledHelperExists {
            return .helperMissingInBundle
        }
        guard facts.bundleSignatureValid else {
            return .identityUnverifiable(reason: "App bundle code signature verification failed.")
        }
        guard let sealedHash = facts.sealedBundledHelperSHA256, !sealedHash.isEmpty else {
            return .identityUnverifiable(reason: "App bundle is missing sealed daemon helper digest metadata.")
        }
        guard let expectedHash = facts.bundledHelperSHA256, !expectedHash.isEmpty else {
            return .identityUnverifiable(reason: "Unable to verify bundled daemon helper hash.")
        }
        guard sealedHash == expectedHash else {
            return .identityUnverifiable(reason: "Bundled daemon helper digest does not match sealed app bundle metadata.")
        }

        if facts.isXPCConnected {
            let diskFilesMissing = !facts.installedPlistExists || !facts.installedBinaryExists

            if let runningVer = facts.runningDaemonVersion, !runningVer.isEmpty {
                let cmp = HodorVersion.compare(
                    version: runningVer,
                    build: facts.runningDaemonBuild,
                    toVersion: facts.bundledVersion,
                    build: facts.bundledBuild
                )
                switch cmp {
                case .orderedDescending:
                    // Always classify a newer running daemon as downgradeAvailable, even if disk files are missing (P2-04).
                    return .downgradeAvailable(installedVersion: runningVer, bundledVersion: facts.bundledVersion)
                case .orderedAscending:
                    return .upgradeRequired(installedVersion: runningVer, bundledVersion: facts.bundledVersion)
                case .orderedSame:
                    if diskFilesMissing {
                        return .reinstallRequired(version: facts.bundledVersion)
                    }
                    let runningHashMatches = (facts.runningDaemonSHA256 == sealedHash)
                    let diskHashMatches = (facts.installedBinarySHA256 == sealedHash)
                    if !runningHashMatches || !diskHashMatches {
                        return .reinstallRequired(version: facts.bundledVersion)
                    }
                    return .running
                }
            }

            // Legacy daemon without version metadata -> requires upgrade.
            return .upgradeRequired(installedVersion: nil, bundledVersion: facts.bundledVersion)
        }

        if !facts.installedPlistExists && !facts.installedBinaryExists {
            return .notInstalled
        }

        let incomplete = !(facts.installedPlistExists && facts.installedBinaryExists)
        return .installedNotRunning(incompleteInstall: incomplete)
    }
}
