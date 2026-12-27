import Foundation

public enum LidState: String, Codable, Sendable, Equatable {
    case open
    case closed
    case unknown
}

public enum DisplayPresence: String, Codable, Sendable, Equatable {
    case noExternal
    case hasExternal
    case unknown
}

public enum ThermalLevel: String, Codable, Sendable, Equatable {
    case nominal
    case fair
    case serious
    case critical
}

public struct PowerSnapshot: Codable, Sendable, Equatable {
    public let onAC: Bool
    public let percent: Int?
    public let isValid: Bool

    public init(onAC: Bool, percent: Int?, isValid: Bool = true) {
        self.onAC = onAC
        self.percent = percent
        self.isValid = isValid
    }

    private enum CodingKeys: String, CodingKey {
        case onAC, percent, isValid
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.onAC = try c.decode(Bool.self, forKey: .onAC)
        self.percent = try c.decodeIfPresent(Int.self, forKey: .percent)
        self.isValid = try c.decodeIfPresent(Bool.self, forKey: .isValid) ?? true
    }
}

public struct HodorConfig: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var lowBatteryThreshold: Int
    public var recoveryBatteryThreshold: Int
    public var deadline: Date?
    public var untilUnplug: Bool
    /// Boot session identifier recorded when the user enabled the current hold session.
    /// Kept independent of `PersistedState.ownedByHodor` so clean shutdown or temporary safety release
    /// can never defeat reboot auto-reset (P0-01).
    public var sessionBootID: String?
    public var updatedAt: Date

    public init(
        enabled: Bool = false,
        lowBatteryThreshold: Int = 15,
        recoveryBatteryThreshold: Int = 20,
        deadline: Date? = nil,
        untilUnplug: Bool = false,
        sessionBootID: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.enabled = enabled
        self.lowBatteryThreshold = lowBatteryThreshold
        self.recoveryBatteryThreshold = recoveryBatteryThreshold
        self.deadline = deadline
        self.untilUnplug = untilUnplug
        self.sessionBootID = sessionBootID
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, lowBatteryThreshold, recoveryBatteryThreshold, deadline, untilUnplug, sessionBootID, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        let rawLow = try c.decodeIfPresent(Int.self, forKey: .lowBatteryThreshold) ?? 15
        let clampedLow = max(5, min(50, rawLow))
        let rawRec = try c.decodeIfPresent(Int.self, forKey: .recoveryBatteryThreshold) ?? 20
        let clampedRec = max(clampedLow + 3, min(80, rawRec))
        self.lowBatteryThreshold = clampedLow
        self.recoveryBatteryThreshold = clampedRec
        self.deadline = try c.decodeIfPresent(Date.self, forKey: .deadline)
        self.untilUnplug = try c.decodeIfPresent(Bool.self, forKey: .untilUnplug) ?? false
        self.sessionBootID = try c.decodeIfPresent(String.self, forKey: .sessionBootID)
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }
}

public enum ConfigLoadResult: Sendable, Equatable {
    case valid(HodorConfig)
    case missing
    case corrupt(String)
    case ioError(String)
}

/// Protocol allowing HodorCore to distinguish post-commit durability failures (where primary file
/// replacement already occurred on disk) from pre-commit write failures (P1-R4-05).
public protocol PostCommitError: Error {
    var isPostCommitFailure: Bool { get }
}

public struct PersistedState: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 2

    public var version: Int
    public var ownedByHodor: Bool
    public var originalDisableSleep: Bool?
    public var lowBatteryLatched: Bool
    public var thermalLatched: Bool
    public var bootID: String?
    /// Durable target value for an in-flight or failed restoration that must be retried with priority.
    public var pendingRestoreTarget: Bool?
    /// Durable intent to reset config.json to disabled even if no hold is currently owned (P1-R2-01).
    public var pendingConfigReset: Bool
    /// True when a Hodor-managed safety release while lid-closed still needs `pmset sleepnow`.
    public var pendingEmergencySleep: Bool
    /// True when recovery state could not be loaded/verified; refuses new holds until resolved.
    public var recoveryRequired: Bool
    /// True when an explicit `restore` recovery transaction is in progress so retries can clear `recoveryRequired` (P1-R3-06).
    public var manualRecoveryInProgress: Bool
    /// Verified target persisted across GUI `prepareUninstall` -> CLI `uninstall` handoff (P1-R3-09).
    public var uninstallVerifiedTarget: Bool?
    /// Non-persisted runtime flag indicating an in-memory pending intent has not yet been durably committed to disk (P0-R3-04).
    public var pendingIntentUncommitted: Bool
    /// Non-persisted runtime flag confirming that `ownedByHodor == true` (with `originalDisableSleep`) was durably
    /// committed to primary disk at least once in this session or loaded from disk (P0-R4-03).
    public var durableOwnershipEstablished: Bool
    /// Non-persisted runtime flag recording that `pmset sleepnow` already succeeded for the current emergency release,
    /// preventing duplicate sleep replays if final cleanup persistence fails (P1-R4-06).
    public var emergencySleepCompletedInProcess: Bool
    /// Non-persisted runtime flag indicating primary state.json was renamed with `ownedByHodor == true`,
    /// but full post-commit durability (parent dir fsync + backup) has not yet completed (P1-02).
    public var ownershipSyncPending: Bool
    public var lastError: String?
    public var updatedAt: Date

    public init(
        version: Int = PersistedState.currentSchemaVersion,
        ownedByHodor: Bool = false,
        originalDisableSleep: Bool? = nil,
        lowBatteryLatched: Bool = false,
        thermalLatched: Bool = false,
        bootID: String? = nil,
        pendingRestoreTarget: Bool? = nil,
        pendingConfigReset: Bool = false,
        pendingEmergencySleep: Bool = false,
        recoveryRequired: Bool = false,
        manualRecoveryInProgress: Bool = false,
        uninstallVerifiedTarget: Bool? = nil,
        pendingIntentUncommitted: Bool = false,
        durableOwnershipEstablished: Bool = false,
        emergencySleepCompletedInProcess: Bool = false,
        ownershipSyncPending: Bool = false,
        lastError: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.version = version
        self.ownedByHodor = ownedByHodor
        self.originalDisableSleep = originalDisableSleep
        self.lowBatteryLatched = lowBatteryLatched
        self.thermalLatched = thermalLatched
        self.bootID = bootID
        self.pendingRestoreTarget = pendingRestoreTarget
        self.pendingConfigReset = pendingConfigReset
        self.pendingEmergencySleep = pendingEmergencySleep
        self.recoveryRequired = recoveryRequired
        self.manualRecoveryInProgress = manualRecoveryInProgress
        self.uninstallVerifiedTarget = uninstallVerifiedTarget
        self.pendingIntentUncommitted = pendingIntentUncommitted
        self.durableOwnershipEstablished = durableOwnershipEstablished
        self.emergencySleepCompletedInProcess = emergencySleepCompletedInProcess
        self.ownershipSyncPending = ownershipSyncPending
        self.lastError = lastError
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case version, ownedByHodor, originalDisableSleep, lowBatteryLatched, thermalLatched
        case bootID, bootTime, pendingRestoreTarget, pendingConfigReset, pendingEmergencySleep
        case recoveryRequired, manualRecoveryInProgress, uninstallVerifiedTarget, lastError, updatedAt
    }

    /// Strict schema v2 decoding with explicit v1 -> v2 migration defaults (P0-R3-03, P2-R4-01).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let ver = try c.decode(Int.self, forKey: .version)
        self.ownedByHodor = try c.decode(Bool.self, forKey: .ownedByHodor)
        self.originalDisableSleep = try c.decodeIfPresent(Bool.self, forKey: .originalDisableSleep)

        if ver == 1 {
            self.version = Self.currentSchemaVersion
            self.lowBatteryLatched = try c.decodeIfPresent(Bool.self, forKey: .lowBatteryLatched) ?? false
            self.thermalLatched = try c.decodeIfPresent(Bool.self, forKey: .thermalLatched) ?? false
            if let bid = try c.decodeIfPresent(String.self, forKey: .bootID) {
                self.bootID = bid
            } else if let legacyBootTime = try c.decodeIfPresent(Int64.self, forKey: .bootTime), legacyBootTime > 0 {
                self.bootID = "boot:\(legacyBootTime)"
            } else {
                self.bootID = nil
            }
            self.pendingRestoreTarget = try c.decodeIfPresent(Bool.self, forKey: .pendingRestoreTarget)
            self.pendingConfigReset = try c.decodeIfPresent(Bool.self, forKey: .pendingConfigReset) ?? false
            self.pendingEmergencySleep = try c.decodeIfPresent(Bool.self, forKey: .pendingEmergencySleep) ?? false
            self.recoveryRequired = try c.decodeIfPresent(Bool.self, forKey: .recoveryRequired) ?? false
            self.manualRecoveryInProgress = try c.decodeIfPresent(Bool.self, forKey: .manualRecoveryInProgress) ?? false
            self.uninstallVerifiedTarget = try c.decodeIfPresent(Bool.self, forKey: .uninstallVerifiedTarget)
            self.lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
            self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        } else {
            // Strict schema v2 decoding: all mandatory safety fields must be present (P0-R3-03, P2-R4-01).
            self.version = ver
            self.lowBatteryLatched = try c.decode(Bool.self, forKey: .lowBatteryLatched)
            self.thermalLatched = try c.decode(Bool.self, forKey: .thermalLatched)
            self.bootID = try c.decodeIfPresent(String.self, forKey: .bootID)
            self.pendingRestoreTarget = try c.decodeIfPresent(Bool.self, forKey: .pendingRestoreTarget)
            self.pendingConfigReset = try c.decode(Bool.self, forKey: .pendingConfigReset)
            self.pendingEmergencySleep = try c.decode(Bool.self, forKey: .pendingEmergencySleep)
            self.recoveryRequired = try c.decode(Bool.self, forKey: .recoveryRequired)
            self.manualRecoveryInProgress = try c.decode(Bool.self, forKey: .manualRecoveryInProgress)
            self.uninstallVerifiedTarget = try c.decodeIfPresent(Bool.self, forKey: .uninstallVerifiedTarget)
            self.lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
            self.updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        }
        self.pendingIntentUncommitted = false
        self.durableOwnershipEstablished = self.ownedByHodor
        self.emergencySleepCompletedInProcess = false
        self.ownershipSyncPending = false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(ownedByHodor, forKey: .ownedByHodor)
        try c.encodeIfPresent(originalDisableSleep, forKey: .originalDisableSleep)
        try c.encode(lowBatteryLatched, forKey: .lowBatteryLatched)
        try c.encode(thermalLatched, forKey: .thermalLatched)
        try c.encodeIfPresent(bootID, forKey: .bootID)
        try c.encodeIfPresent(pendingRestoreTarget, forKey: .pendingRestoreTarget)
        try c.encode(pendingConfigReset, forKey: .pendingConfigReset)
        try c.encode(pendingEmergencySleep, forKey: .pendingEmergencySleep)
        try c.encode(recoveryRequired, forKey: .recoveryRequired)
        try c.encode(manualRecoveryInProgress, forKey: .manualRecoveryInProgress)
        try c.encodeIfPresent(uninstallVerifiedTarget, forKey: .uninstallVerifiedTarget)
        try c.encodeIfPresent(lastError, forKey: .lastError)
        try c.encode(updatedAt, forKey: .updatedAt)
    }

    /// Strict cross-field semantic validation (P0-R3-03, P0-R4-01, P2-R4-01).
    public func validateInvariants() -> String? {
        guard version == 1 || version == Self.currentSchemaVersion else {
            return "Unsupported state schema version: \(version)"
        }
        if ownedByHodor {
            guard originalDisableSleep != nil else {
                return "Corrupt state: ownedByHodor is true but originalDisableSleep is nil"
            }
            guard let bid = bootID, !bid.isEmpty else {
                return "Corrupt state: ownedByHodor is true but bootID is missing"
            }
            if recoveryRequired {
                return "Corrupt state: ownedByHodor cannot be true while recoveryRequired is true"
            }
            if pendingConfigReset && pendingRestoreTarget == nil {
                return "Corrupt state: ownedByHodor with pendingConfigReset requires pendingRestoreTarget"
            }
        } else {
            if originalDisableSleep != nil {
                return "Corrupt state: orphaned originalDisableSleep while ownedByHodor is false"
            }
            if pendingRestoreTarget == true {
                return "Corrupt state: pendingRestoreTarget=true requires ownedByHodor and originalDisableSleep=true"
            }
        }
        if let pending = pendingRestoreTarget, let orig = originalDisableSleep, pending != orig {
            return "Corrupt state: pendingRestoreTarget (\(pending)) contradicts originalDisableSleep (\(orig))"
        }
        if pendingRestoreTarget == true && !(ownedByHodor && originalDisableSleep == true) {
            return "Corrupt state: pendingRestoreTarget=true without recorded originalDisableSleep=true ownership"
        }
        if recoveryRequired {
            if pendingRestoreTarget == true {
                return "Corrupt state: recoveryRequired cannot target SleepDisabled=1"
            }
            if pendingEmergencySleep {
                return "Corrupt state: recoveryRequired cannot combine with pendingEmergencySleep"
            }
        }
        if pendingEmergencySleep && (pendingRestoreTarget == true || manualRecoveryInProgress) {
            return "Corrupt state: pendingEmergencySleep cannot combine with pendingRestoreTarget=true or manualRecoveryInProgress"
        }
        if manualRecoveryInProgress && pendingRestoreTarget == nil && !pendingConfigReset {
            return "Corrupt state: orphaned manualRecoveryInProgress without pendingRestoreTarget or pendingConfigReset"
        }
        return nil
    }

    /// Compares all persisted semantic fields excluding `updatedAt` and runtime-only flags (P2-02).
    public func isSemanticallyEqual(to other: PersistedState) -> Bool {
        version == other.version
            && ownedByHodor == other.ownedByHodor
            && originalDisableSleep == other.originalDisableSleep
            && lowBatteryLatched == other.lowBatteryLatched
            && thermalLatched == other.thermalLatched
            && bootID == other.bootID
            && pendingRestoreTarget == other.pendingRestoreTarget
            && pendingConfigReset == other.pendingConfigReset
            && pendingEmergencySleep == other.pendingEmergencySleep
            && recoveryRequired == other.recoveryRequired
            && manualRecoveryInProgress == other.manualRecoveryInProgress
            && uninstallVerifiedTarget == other.uninstallVerifiedTarget
            && lastError == other.lastError
    }
}

public enum StateLoadResult: Sendable, Equatable {
    case valid(PersistedState)
    case missing
    case corrupt(String)
    case ioError(String)
}

public struct HodorStatusSnapshot: Codable, Sendable, Equatable {
    public let daemonPID: Int32
    public let daemonVersion: String?
    public let daemonBuild: String?
    public let daemonBinarySHA256: String?
    public let desiredEnabled: Bool
    public let ownedByHodor: Bool
    public let sleepDisabledActual: Bool?
    public let originalDisableSleep: Bool?
    public let lid: LidState
    public let power: PowerSnapshot
    public let display: DisplayPresence
    public let thermal: ThermalLevel
    public let lowBatteryLatched: Bool
    public let thermalLatched: Bool
    public let recoveryRequired: Bool
    public let pendingRestore: Bool
    public let pendingConfigReset: Bool
    public let pendingEmergencySleep: Bool
    public let maintenanceMode: Bool
    public let lowBatteryThreshold: Int
    public let recoveryBatteryThreshold: Int
    public let deadline: Date?
    public let untilUnplug: Bool
    public let lastError: String?

    public init(
        daemonPID: Int32,
        daemonVersion: String? = nil,
        daemonBuild: String? = nil,
        daemonBinarySHA256: String? = nil,
        desiredEnabled: Bool,
        ownedByHodor: Bool,
        sleepDisabledActual: Bool?,
        originalDisableSleep: Bool?,
        lid: LidState,
        power: PowerSnapshot,
        display: DisplayPresence,
        thermal: ThermalLevel,
        lowBatteryLatched: Bool,
        thermalLatched: Bool,
        recoveryRequired: Bool = false,
        pendingRestore: Bool = false,
        pendingConfigReset: Bool = false,
        pendingEmergencySleep: Bool = false,
        maintenanceMode: Bool = false,
        lowBatteryThreshold: Int,
        recoveryBatteryThreshold: Int,
        deadline: Date?,
        untilUnplug: Bool,
        lastError: String?
    ) {
        self.daemonPID = daemonPID
        self.daemonVersion = daemonVersion
        self.daemonBuild = daemonBuild
        self.daemonBinarySHA256 = daemonBinarySHA256
        self.desiredEnabled = desiredEnabled
        self.ownedByHodor = ownedByHodor
        self.sleepDisabledActual = sleepDisabledActual
        self.originalDisableSleep = originalDisableSleep
        self.lid = lid
        self.power = power
        self.display = display
        self.thermal = thermal
        self.lowBatteryLatched = lowBatteryLatched
        self.thermalLatched = thermalLatched
        self.recoveryRequired = recoveryRequired
        self.pendingRestore = pendingRestore
        self.pendingConfigReset = pendingConfigReset
        self.pendingEmergencySleep = pendingEmergencySleep
        self.maintenanceMode = maintenanceMode
        self.lowBatteryThreshold = lowBatteryThreshold
        self.recoveryBatteryThreshold = recoveryBatteryThreshold
        self.deadline = deadline
        self.untilUnplug = untilUnplug
        self.lastError = lastError
    }

    private enum CodingKeys: String, CodingKey {
        case daemonPID
        case daemonVersion
        case daemonBuild
        case daemonBinarySHA256
        case desiredEnabled
        case ownedByHodor
        case sleepDisabledActual
        case originalDisableSleep
        case lid
        case power
        case display
        case thermal
        case lowBatteryLatched
        case thermalLatched
        case recoveryRequired
        case pendingRestore
        case pendingConfigReset
        case pendingEmergencySleep
        case maintenanceMode
        case lowBatteryThreshold
        case recoveryBatteryThreshold
        case deadline
        case untilUnplug
        case lastError
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.daemonPID = try c.decode(Int32.self, forKey: .daemonPID)
        self.daemonVersion = try c.decodeIfPresent(String.self, forKey: .daemonVersion)
        self.daemonBuild = try c.decodeIfPresent(String.self, forKey: .daemonBuild)
        self.daemonBinarySHA256 = try c.decodeIfPresent(String.self, forKey: .daemonBinarySHA256)
        self.desiredEnabled = try c.decode(Bool.self, forKey: .desiredEnabled)
        self.ownedByHodor = try c.decode(Bool.self, forKey: .ownedByHodor)
        self.sleepDisabledActual = try c.decodeIfPresent(Bool.self, forKey: .sleepDisabledActual)
        self.originalDisableSleep = try c.decodeIfPresent(Bool.self, forKey: .originalDisableSleep)
        self.lid = try c.decode(LidState.self, forKey: .lid)
        self.power = try c.decode(PowerSnapshot.self, forKey: .power)
        self.display = try c.decode(DisplayPresence.self, forKey: .display)
        self.thermal = try c.decode(ThermalLevel.self, forKey: .thermal)
        self.lowBatteryLatched = try c.decode(Bool.self, forKey: .lowBatteryLatched)
        self.thermalLatched = try c.decode(Bool.self, forKey: .thermalLatched)
        self.recoveryRequired = try c.decodeIfPresent(Bool.self, forKey: .recoveryRequired) ?? false
        self.pendingRestore = try c.decodeIfPresent(Bool.self, forKey: .pendingRestore) ?? false
        self.pendingConfigReset = try c.decodeIfPresent(Bool.self, forKey: .pendingConfigReset) ?? false
        self.pendingEmergencySleep = try c.decodeIfPresent(Bool.self, forKey: .pendingEmergencySleep) ?? false
        self.maintenanceMode = try c.decodeIfPresent(Bool.self, forKey: .maintenanceMode) ?? false
        self.lowBatteryThreshold = try c.decode(Int.self, forKey: .lowBatteryThreshold)
        self.recoveryBatteryThreshold = try c.decode(Int.self, forKey: .recoveryBatteryThreshold)
        self.deadline = try c.decodeIfPresent(Date.self, forKey: .deadline)
        self.untilUnplug = try c.decode(Bool.self, forKey: .untilUnplug)
        self.lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
    }
}

public struct ReconcileInputs: Sendable, Equatable {
    public let config: HodorConfig
    public let lid: LidState
    public let lidChanged: Bool
    public let power: PowerSnapshot
    public let display: DisplayPresence
    public let thermal: ThermalLevel
    public let sleepDisabledActual: Bool?
    public let currentBootID: String?
    public let maintenanceMode: Bool
    /// True when `config` is a synthetic fallback (missing/corrupt/unreadable with no cached valid config),
    /// so percentage-based recovery thresholds cannot be trusted to clear `lowBatteryLatched` (P0-R7-01).
    public let configUnavailable: Bool

    public init(
        config: HodorConfig,
        lid: LidState,
        lidChanged: Bool,
        power: PowerSnapshot,
        display: DisplayPresence,
        thermal: ThermalLevel = .nominal,
        sleepDisabledActual: Bool?,
        currentBootID: String?,
        maintenanceMode: Bool = false,
        configUnavailable: Bool = false
    ) {
        self.config = config
        self.lid = lid
        self.lidChanged = lidChanged
        self.power = power
        self.display = display
        self.thermal = thermal
        self.sleepDisabledActual = sleepDisabledActual
        self.currentBootID = currentBootID
        self.maintenanceMode = maintenanceMode
        self.configUnavailable = configUnavailable
    }
}

public enum ReconcileAction: Sendable, Equatable {
    case persistState(PersistedState)
    case resetConfigToDisabled
    case setSleepDisabled(Bool)
    case displaySleepNow
    case systemSleepNow
}

public struct ReconcileResult: Sendable, Equatable {
    public let nextState: PersistedState
    public let actions: [ReconcileAction]
    /// True when restoration was triggered by a boot session mismatch from an older boot (P0-04).
    public let isRebootRecovery: Bool
    /// True when transient `SleepDisabled` readback was unavailable and automatic retry is required (P1-03).
    public let readbackUnavailable: Bool

    public init(
        nextState: PersistedState,
        actions: [ReconcileAction],
        isRebootRecovery: Bool = false,
        readbackUnavailable: Bool = false
    ) {
        self.nextState = nextState
        self.actions = actions
        self.isRebootRecovery = isRebootRecovery
        self.readbackUnavailable = readbackUnavailable
    }
}

/// Shared fractional-second ISO-8601 JSON coding helpers (P2-R2-01).
public enum HodorJSONCoding {
    public static func makeEncoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .custom { date, encoder in
            let fmt = ISO8601DateFormatter()
            fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var container = encoder.singleValueContainer()
            try container.encode(fmt.string(from: date))
        }
        return enc
    }

    public static func makeDecoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let str = try container.decode(String.self)
            let frac = ISO8601DateFormatter()
            frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = frac.date(from: str) { return d }
            let basic = ISO8601DateFormatter()
            basic.formatOptions = [.withInternetDateTime]
            if let d = basic.date(from: str) { return d }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO-8601 date: \(str)")
        }
        return dec
    }
}
