import Foundation
import Testing
@testable import HodorCore

@Suite("Hodor Snapshot Compatibility & Daemon Installation Evaluator Tests")
struct InstallationAndSnapshotTests {
    @Test("HodorStatusSnapshot decodes legacy daemon JSON without version/build/hash fields")
    func testSnapshotBackwardCompatibleDecoding() throws {
        let legacyJSON = """
        {
          "daemonPID": 1234,
          "desiredEnabled": true,
          "ownedByHodor": true,
          "sleepDisabledActual": true,
          "originalDisableSleep": false,
          "lid": "open",
          "power": { "onAC": true, "percent": 88, "isValid": true },
          "display": "noExternal",
          "thermal": "nominal",
          "lowBatteryLatched": false,
          "thermalLatched": false,
          "lowBatteryThreshold": 15,
          "recoveryBatteryThreshold": 20,
          "untilUnplug": false
        }
        """
        let dec = HodorJSONCoding.makeDecoder()
        let snap = try dec.decode(HodorStatusSnapshot.self, from: Data(legacyJSON.utf8))
        #expect(snap.daemonPID == 1234)
        #expect(snap.daemonVersion == nil)
        #expect(snap.daemonBuild == nil)
        #expect(snap.daemonBinarySHA256 == nil)
        #expect(snap.desiredEnabled == true)
        #expect(snap.ownedByHodor == true)
        #expect(snap.recoveryRequired == false)
        #expect(snap.maintenanceMode == false)
    }

    @Test("HodorStatusSnapshot round-trips version, build, and binary SHA-256")
    func testSnapshotVersionRoundTrip() throws {
        let original = HodorStatusSnapshot(
            daemonPID: 4321,
            daemonVersion: HodorVersion.marketingVersion,
            daemonBuild: HodorVersion.buildNumber,
            daemonBinarySHA256: "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789",
            desiredEnabled: false,
            ownedByHodor: false,
            sleepDisabledActual: false,
            originalDisableSleep: nil,
            lid: .open,
            power: PowerSnapshot(onAC: true, percent: 100),
            display: .hasExternal,
            thermal: .nominal,
            lowBatteryLatched: false,
            thermalLatched: false,
            lowBatteryThreshold: 15,
            recoveryBatteryThreshold: 20,
            deadline: nil,
            untilUnplug: false,
            lastError: nil
        )
        let enc = HodorJSONCoding.makeEncoder()
        let dec = HodorJSONCoding.makeDecoder()
        let data = try enc.encode(original)
        let decoded = try dec.decode(HodorStatusSnapshot.self, from: data)
        #expect(decoded == original)
    }

    @Test("HodorVersion compares semantic versions and build numbers numerically")
    func testNumericVersionComparison() {
        #expect(HodorVersion.compare(version: "1.0.0", build: "1", toVersion: "1.0.0", build: "1") == .orderedSame)
        #expect(HodorVersion.compare(version: "1.2.0", build: "1", toVersion: "1.10.0", build: "1") == .orderedAscending)
        #expect(HodorVersion.compare(version: "1.10.0", build: "1", toVersion: "1.2.0", build: "1") == .orderedDescending)
        #expect(HodorVersion.compare(version: "1.0.0", build: "2", toVersion: "1.0.0", build: "10") == .orderedAscending)
        #expect(HodorVersion.compare(version: "1.1.0", build: "1", toVersion: "1.0.0", build: "9") == .orderedDescending)
    }

    @Test("DaemonInstallationEvaluator full fail-closed state table including signature, sealed digest, downgrade, and reinstall")
    func testDaemonInstallationEvaluatorStateTable() {
        let hashA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let hashB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

        // 1. App Translocation takes precedence even if XPC is connected or files exist.
        let translocated = DaemonInstallationEvaluator.evaluate(
            DaemonInstallationFacts(
                appBundlePath: "/private/var/folders/xx/yy/T/AppTranslocation/UUID/d/Hodor.app",
                bundledHelperExists: true,
                bundledVersion: "1.0.0",
                bundledBuild: "1",
                bundledHelperSHA256: hashA,
                sealedBundledHelperSHA256: hashA,
                installedPlistExists: true,
                installedBinaryExists: true,
                installedBinarySHA256: hashA,
                isXPCConnected: true,
                runningDaemonVersion: "1.0.0",
                runningDaemonBuild: "1",
                runningDaemonSHA256: hashA
            )
        )
        #expect(translocated == .appTranslocated)

        // 2. Missing bundled helper inside .app bundle.
        let missingHelper = DaemonInstallationEvaluator.evaluate(
            DaemonInstallationFacts(
                appBundlePath: "/Applications/Hodor.app",
                bundledHelperExists: false,
                installedPlistExists: false,
                installedBinaryExists: false,
                isXPCConnected: false
            )
        )
        #expect(missingHelper == .helperMissingInBundle)

        // 2a. Invalid bundle code signature -> identityUnverifiable (P0-01).
        let badSignature = DaemonInstallationEvaluator.evaluate(
            DaemonInstallationFacts(
                appBundlePath: "/Applications/Hodor.app",
                bundledHelperExists: true,
                bundleSignatureValid: false,
                bundledVersion: "1.0.0",
                bundledBuild: "1",
                bundledHelperSHA256: hashA,
                sealedBundledHelperSHA256: hashA,
                installedPlistExists: true,
                installedBinaryExists: true,
                installedBinarySHA256: hashA,
                isXPCConnected: true,
                runningDaemonVersion: "1.0.0",
                runningDaemonBuild: "1",
                runningDaemonSHA256: hashA
            )
        )
        if case .identityUnverifiable = badSignature {
            // expected
        } else {
            Issue.record("Expected .identityUnverifiable when bundleSignatureValid is false, got \(badSignature)")
        }

        // 2b. Missing sealed digest -> identityUnverifiable (fail closed, P0-01).
        let missingSealed = DaemonInstallationEvaluator.evaluate(
            DaemonInstallationFacts(
                appBundlePath: "/Applications/Hodor.app",
                bundledHelperExists: true,
                bundledVersion: "1.0.0",
                bundledBuild: "1",
                bundledHelperSHA256: hashA,
                sealedBundledHelperSHA256: nil,
                installedPlistExists: true,
                installedBinaryExists: true,
                installedBinarySHA256: hashA,
                isXPCConnected: true,
                runningDaemonVersion: "1.0.0",
                runningDaemonBuild: "1",
                runningDaemonSHA256: hashA
            )
        )
        if case .identityUnverifiable = missingSealed {
            // expected
        } else {
            Issue.record("Expected .identityUnverifiable when sealedBundledHelperSHA256 is nil, got \(missingSealed)")
        }

        // 2c. Missing expected hash -> identityUnverifiable.
        let missingHash = DaemonInstallationEvaluator.evaluate(
            DaemonInstallationFacts(
                appBundlePath: "/Applications/Hodor.app",
                bundledHelperExists: true,
                bundledVersion: "1.0.0",
                bundledBuild: "1",
                bundledHelperSHA256: nil,
                sealedBundledHelperSHA256: hashA,
                installedPlistExists: true,
                installedBinaryExists: true,
                installedBinarySHA256: hashB,
                isXPCConnected: true,
                runningDaemonVersion: "1.0.0",
                runningDaemonBuild: "1",
                runningDaemonSHA256: hashB
            )
        )
        if case .identityUnverifiable = missingHash {
            // expected
        } else {
            Issue.record("Expected .identityUnverifiable when bundledHelperSHA256 is nil, got \(missingHash)")
        }

        // 2d. Sealed Info.plist hash mismatch -> identityUnverifiable (P0-01).
        let sealedMismatch = DaemonInstallationEvaluator.evaluate(
            DaemonInstallationFacts(
                appBundlePath: "/Applications/Hodor.app",
                bundledHelperExists: true,
                bundledVersion: "1.0.0",
                bundledBuild: "1",
                bundledHelperSHA256: hashB,
                sealedBundledHelperSHA256: hashA,
                installedPlistExists: true,
                installedBinaryExists: true,
                installedBinarySHA256: hashA,
                isXPCConnected: true,
                runningDaemonVersion: "1.0.0",
                runningDaemonBuild: "1",
                runningDaemonSHA256: hashA
            )
        )
        if case .identityUnverifiable = sealedMismatch {
            // expected
        } else {
            Issue.record("Expected .identityUnverifiable when sealed hash mismatches, got \(sealedMismatch)")
        }

        // 3. Not installed (neither plist nor binary, XPC disconnected).
        let notInstalled = DaemonInstallationEvaluator.evaluate(
            DaemonInstallationFacts(
                appBundlePath: "/Applications/Hodor.app",
                bundledHelperExists: true,
                bundledHelperSHA256: hashA,
                sealedBundledHelperSHA256: hashA,
                installedPlistExists: false,
                installedBinaryExists: false,
                isXPCConnected: false
            )
        )
        #expect(notInstalled == .notInstalled)

        // 4a. Installed completely but not running.
        let installedStopped = DaemonInstallationEvaluator.evaluate(
            DaemonInstallationFacts(
                appBundlePath: "/Applications/Hodor.app",
                bundledHelperExists: true,
                bundledHelperSHA256: hashA,
                sealedBundledHelperSHA256: hashA,
                installedPlistExists: true,
                installedBinaryExists: true,
                installedBinarySHA256: hashA,
                isXPCConnected: false
            )
        )
        #expect(installedStopped == .installedNotRunning(incompleteInstall: false))

        // 4b. Incomplete install (only plist exists, binary missing).
        let incompletePlistOnly = DaemonInstallationEvaluator.evaluate(
            DaemonInstallationFacts(
                appBundlePath: "/Applications/Hodor.app",
                bundledHelperExists: true,
                bundledHelperSHA256: hashA,
                sealedBundledHelperSHA256: hashA,
                installedPlistExists: true,
                installedBinaryExists: false,
                isXPCConnected: false
            )
        )
        #expect(incompletePlistOnly == .installedNotRunning(incompleteInstall: true))

        // 4c. Incomplete install (only binary exists, plist missing).
        let incompleteBinaryOnly = DaemonInstallationEvaluator.evaluate(
            DaemonInstallationFacts(
                appBundlePath: "/Applications/Hodor.app",
                bundledHelperExists: true,
                bundledHelperSHA256: hashA,
                sealedBundledHelperSHA256: hashA,
                installedPlistExists: false,
                installedBinaryExists: true,
                installedBinarySHA256: hashA,
                isXPCConnected: false
            )
        )
        #expect(incompleteBinaryOnly == .installedNotRunning(incompleteInstall: true))

        // 5a. Upgrade required: legacy daemon with nil version/build/hash.
        let legacyUpgrade = DaemonInstallationEvaluator.evaluate(
            DaemonInstallationFacts(
                appBundlePath: "/Applications/Hodor.app",
                bundledHelperExists: true,
                bundledVersion: "1.0.0",
                bundledBuild: "1",
                bundledHelperSHA256: hashA,
                sealedBundledHelperSHA256: hashA,
                installedPlistExists: true,
                installedBinaryExists: true,
                installedBinarySHA256: hashA,
                isXPCConnected: true,
                runningDaemonVersion: nil,
                runningDaemonBuild: nil,
                runningDaemonSHA256: nil
            )
        )
        #expect(legacyUpgrade == .upgradeRequired(installedVersion: nil, bundledVersion: "1.0.0"))

        // 5b. Upgrade required: running daemon older than bundled app.
        let versionUpgrade = DaemonInstallationEvaluator.evaluate(
            DaemonInstallationFacts(
                appBundlePath: "/Applications/Hodor.app",
                bundledHelperExists: true,
                bundledVersion: "1.1.0",
                bundledBuild: "2",
                bundledHelperSHA256: hashA,
                sealedBundledHelperSHA256: hashA,
                installedPlistExists: true,
                installedBinaryExists: true,
                installedBinarySHA256: hashA,
                isXPCConnected: true,
                runningDaemonVersion: "1.0.0",
                runningDaemonBuild: "1",
                runningDaemonSHA256: hashA
            )
        )
        #expect(versionUpgrade == .upgradeRequired(installedVersion: "1.0.0", bundledVersion: "1.1.0"))

        // 5c. Downgrade available: running daemon (1.1.0) is newer than bundled app (1.0.0),
        // even if installed disk files are missing (P2-04).
        let downgrade = DaemonInstallationEvaluator.evaluate(
            DaemonInstallationFacts(
                appBundlePath: "/Applications/Hodor.app",
                bundledHelperExists: true,
                bundledVersion: "1.0.0",
                bundledBuild: "1",
                bundledHelperSHA256: hashA,
                sealedBundledHelperSHA256: hashA,
                installedPlistExists: false,
                installedBinaryExists: false,
                installedBinarySHA256: nil,
                isXPCConnected: true,
                runningDaemonVersion: "1.1.0",
                runningDaemonBuild: "2",
                runningDaemonSHA256: hashB
            )
        )
        #expect(downgrade == .downgradeAvailable(installedVersion: "1.1.0", bundledVersion: "1.0.0"))

        // 5d. Reinstall required: same version/build but running binary SHA-256 differs.
        let hashMismatch = DaemonInstallationEvaluator.evaluate(
            DaemonInstallationFacts(
                appBundlePath: "/Applications/Hodor.app",
                bundledHelperExists: true,
                bundledVersion: "1.0.0",
                bundledBuild: "1",
                bundledHelperSHA256: hashA,
                sealedBundledHelperSHA256: hashA,
                installedPlistExists: true,
                installedBinaryExists: true,
                installedBinarySHA256: hashA,
                isXPCConnected: true,
                runningDaemonVersion: "1.0.0",
                runningDaemonBuild: "1",
                runningDaemonSHA256: hashB
            )
        )
        #expect(hashMismatch == .reinstallRequired(version: "1.0.0"))

        // 6. Fully running and matching version, build, and binary hash.
        let running = DaemonInstallationEvaluator.evaluate(
            DaemonInstallationFacts(
                appBundlePath: "/Applications/Hodor.app",
                bundledHelperExists: true,
                bundledVersion: "1.0.0",
                bundledBuild: "1",
                bundledHelperSHA256: hashA,
                sealedBundledHelperSHA256: hashA,
                installedPlistExists: true,
                installedBinaryExists: true,
                installedBinarySHA256: hashA,
                isXPCConnected: true,
                runningDaemonVersion: "1.0.0",
                runningDaemonBuild: "1",
                runningDaemonSHA256: hashA
            )
        )
        #expect(running == .running)
    }
}
