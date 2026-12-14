import Foundation

public enum AutomationAppearance: String, Codable, Sendable, CaseIterable {
    case light, dark
}

public enum AutomationLocationSource: String, Codable, Sendable {
    case manual, oneTime
}

/// Each rule selects one existing managed asset. Rules do not form a playlist.
public enum AutomationTrigger: Codable, Sendable, Equatable {
    case appearance(AutomationAppearance)
    case daily(hour: Int, minute: Int)
    case solarAltitude(degrees: Double, direction: SolarDirection)

    /// Solar execution shares location eligibility, context baselines and
    /// event consumption without exposing UI presentation choices.
    public var isSolar: Bool {
        switch self {
        case .solarAltitude: true
        case .appearance, .daily: false
        }
    }
}

public struct AutomationLocation: Codable, Sendable, Equatable {
    public var latitude: Double
    public var longitude: Double
    public var timeZoneIdentifier: String
    public var label: String
    public var capturedAt: Date?
    public var source: AutomationLocationSource?

    public init(latitude: Double, longitude: Double, timeZoneIdentifier: String, label: String = "",
                capturedAt: Date? = nil, source: AutomationLocationSource? = nil) {
        self.latitude = latitude
        self.longitude = longitude
        self.timeZoneIdentifier = timeZoneIdentifier
        self.label = label
        self.capturedAt = capturedAt
        self.source = source
    }

    public var timeZone: TimeZone? { TimeZone(identifier: timeZoneIdentifier) }
    public var isValid: Bool {
        latitude.isFinite && longitude.isFinite && (-90...90).contains(latitude)
            && (-180...180).contains(longitude) && timeZone != nil && label.utf8.count <= 512
            && capturedAt?.timeIntervalSince1970.isFinite != false
    }
}

/// Every rule in the active preset participates; switching is controlled globally.
public struct AutomationRule: Codable, Identifiable, Sendable, Equatable {
    public var id: UUID
    public var trigger: AutomationTrigger
    public var targetID: String
    /// No occurrence at or before this instant may be replayed after activation.
    public var activatedAt: Date

    public init(id: UUID = UUID(), trigger: AutomationTrigger,
                targetID: String, activatedAt: Date = Date()) {
        self.id = id
        self.trigger = trigger
        self.targetID = targetID
        self.activatedAt = activatedAt
    }
}

public struct AutomationPreset: Codable, Identifiable, Sendable, Equatable {
    public var id: UUID
    public var name: String
    /// The earlier rule wins when multiple rules have the same occurrence time.
    public var rules: [AutomationRule]

    public init(id: UUID = UUID(), name: String, rules: [AutomationRule] = []) {
        self.id = id
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.rules = rules
    }

}

/// An explicit user action, persisted with the configuration it selects. Ordinary
/// saves and legacy reads never invent an alignment request.
public struct AutomationAlignmentRequest: Codable, Sendable, Equatable {
    public let id: UUID
    public let presetID: UUID
    public let requestedAt: Date
    /// Only an explicit Use, Enable, or Resume action may release a resource
    /// pause. Location and ordinary configuration alignment requests cannot.
    public let resumesResourcePause: Bool?

    public init(id: UUID = UUID(), presetID: UUID, requestedAt: Date = Date(),
                resumesResourcePause: Bool = false) {
        self.id = id; self.presetID = presetID; self.requestedAt = requestedAt
        self.resumesResourcePause = resumesResourcePause ? true : nil
    }
}

public enum AutomationAlignmentPhase: String, Codable, Sendable {
    case requested, waiting, applying, applied, unchanged, failed, uncertain
    public var isTerminal: Bool {
        switch self {
        case .applied, .unchanged, .failed, .uncertain: true
        case .requested, .waiting, .applying: false
        }
    }
}

public enum AutomationAlignmentWaitingReason: String, Codable, Sendable {
    case location, condition, busy
}

/// Agent-owned progress for one explicit request. Terminal results prevent a
/// restart or a later automatic location fix from repeating the request.
public struct AutomationAlignmentState: Codable, Sendable, Equatable {
    public let requestID: UUID
    public let presetID: UUID
    public var phase: AutomationAlignmentPhase
    public var waitingReason: AutomationAlignmentWaitingReason?
    public var ruleID: UUID?
    public var targetID: String?
    public var updatedAt: Date
    public var message: String?

    public init(request: AutomationAlignmentRequest, phase: AutomationAlignmentPhase = .requested,
                waitingReason: AutomationAlignmentWaitingReason? = nil,
                ruleID: UUID? = nil, targetID: String? = nil, updatedAt: Date = Date(), message: String? = nil) {
        requestID = request.id; presetID = request.presetID; self.phase = phase
        self.waitingReason = waitingReason; self.ruleID = ruleID; self.targetID = targetID
        self.updatedAt = updatedAt; self.message = message
    }
}

public struct AutomationDocument: Codable, Sendable, Equatable {
    public static let currentVersion = 6
    public static let defaultPresetID = UUID(uuidString: "AD7EE957-9BA4-5B01-8C2A-50484F4E544F")!
    public static let defaultPresetName = "Default"
    public var version: Int
    public var revision: UInt64
    public var globalEnabled: Bool
    public var activatedAt: Date
    public var location: AutomationLocation?
    public var autoUpdateLocation: Bool
    public var presets: [AutomationPreset]
    public var activePresetID: UUID?
    public var alignmentRequest: AutomationAlignmentRequest?

    public mutating func requestAlignment(at date: Date = Date(), resumingResourcePause: Bool = false) {
        guard globalEnabled, let activePresetID else { alignmentRequest = nil; return }
        alignmentRequest = AutomationAlignmentRequest(presetID: activePresetID, requestedAt: date,
            resumesResourcePause: resumingResourcePause)
    }

    public var activePreset: AutomationPreset? {
        presets.first { $0.id == activePresetID }
    }

    /// Compatibility view for scheduling and existing active-rule callers.
    /// An absent active preset stays absent; this setter never chooses one.
    /// Editors for an inactive preset must mutate that preset's rules directly.
    public var rules: [AutomationRule] {
        get { activePreset?.rules ?? [] }
        set {
            guard let index = presets.firstIndex(where: { $0.id == activePresetID }) else { return }
            presets[index].rules = newValue
        }
    }

    public init(version: Int = currentVersion, revision: UInt64 = 0, globalEnabled: Bool = false,
                activatedAt: Date = Date(), location: AutomationLocation? = nil, autoUpdateLocation: Bool = false,
                rules: [AutomationRule] = []) {
        self.version = version
        self.revision = revision
        self.globalEnabled = globalEnabled
        self.activatedAt = activatedAt
        self.location = location
        self.autoUpdateLocation = autoUpdateLocation
        self.presets = [AutomationPreset(id: Self.defaultPresetID, name: Self.defaultPresetName, rules: rules)]
        self.activePresetID = Self.defaultPresetID
    }

    public init(version: Int = currentVersion, revision: UInt64 = 0, globalEnabled: Bool = false,
                activatedAt: Date = Date(), location: AutomationLocation? = nil, autoUpdateLocation: Bool = false,
                presets: [AutomationPreset], activePresetID: UUID? = nil) {
        self.version = version
        self.revision = revision
        self.globalEnabled = globalEnabled
        self.activatedAt = activatedAt
        self.location = location
        self.autoUpdateLocation = autoUpdateLocation
        self.presets = presets
        self.activePresetID = activePresetID
    }

    private enum CodingKeys: String, CodingKey {
        case version, revision, globalEnabled, activatedAt, location, autoUpdateLocation, presets, activePresetID, rules, alignmentRequest
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let storedVersion = try values.decode(Int.self, forKey: .version)
        guard (1...Self.currentVersion).contains(storedVersion) else {
            throw AutomationStoreError.unsupportedVersion(storedVersion)
        }
        version = Self.currentVersion
        revision = try values.decode(UInt64.self, forKey: .revision)
        globalEnabled = try values.decode(Bool.self, forKey: .globalEnabled)
        activatedAt = try values.decode(Date.self, forKey: .activatedAt)
        location = try values.decodeIfPresent(AutomationLocation.self, forKey: .location)
        autoUpdateLocation = storedVersion < 3 ? false : try values.decode(Bool.self, forKey: .autoUpdateLocation)
        alignmentRequest = storedVersion < 4 ? nil : try values.decodeIfPresent(AutomationAlignmentRequest.self, forKey: .alignmentRequest)
        if storedVersion == 1 {
            presets = [AutomationPreset(id: Self.defaultPresetID, name: Self.defaultPresetName,
                rules: try values.decode([AutomationRule].self, forKey: .rules))]
            activePresetID = Self.defaultPresetID
        } else {
            presets = try values.decode([AutomationPreset].self, forKey: .presets)
            guard values.contains(.activePresetID) else {
                throw AutomationStoreError.invalidDocument("Missing active preset selection.")
            }
            activePresetID = try values.decodeIfPresent(UUID.self, forKey: .activePresetID)
        }
        if storedVersion < 6, presets.flatMap(\.rules).contains(where: {
            if case .solarAltitude = $0.trigger { return true }; return false
        }) {
            throw AutomationStoreError.invalidDocument("Solar-altitude triggers require automation rules version 6.")
        }
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        try validate()
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(Self.currentVersion, forKey: .version)
        try values.encode(revision, forKey: .revision)
        try values.encode(globalEnabled, forKey: .globalEnabled)
        try values.encode(activatedAt, forKey: .activatedAt)
        try values.encodeIfPresent(location, forKey: .location)
        try values.encode(autoUpdateLocation, forKey: .autoUpdateLocation)
        try values.encode(presets, forKey: .presets)
        try values.encode(activePresetID, forKey: .activePresetID)
        try values.encodeIfPresent(alignmentRequest, forKey: .alignmentRequest)
    }

    public func validate() throws {
        guard version == Self.currentVersion else { throw AutomationStoreError.unsupportedVersion(version) }
        guard activatedAt.timeIntervalSince1970.isFinite, presets.count <= 32,
              Set(presets.map(\.id)).count == presets.count,
              activePresetID == nil || presets.contains(where: { $0.id == activePresetID }) else {
            throw AutomationStoreError.invalidDocument("Invalid preset count, duplicate identifiers, active preset, or activation date.")
        }
        if let location, !location.isValid {
            throw AutomationStoreError.invalidDocument("Invalid automation location or time zone.")
        }
        if let alignmentRequest {
            guard alignmentRequest.presetID == activePresetID,
                  alignmentRequest.requestedAt.timeIntervalSince1970.isFinite else {
                throw AutomationStoreError.invalidDocument("Invalid preset alignment request.")
            }
        }
        for preset in presets {
            guard !preset.name.isEmpty, preset.name == preset.name.trimmingCharacters(in: .whitespacesAndNewlines),
                  preset.name.count <= 80, preset.name.utf8.count <= 512, preset.rules.count <= 128 else {
                throw AutomationStoreError.invalidDocument("A preset must have a trimmed name of 1–80 characters and no more than 128 rules.")
            }
        }
        let allRules = presets.flatMap(\.rules)
        guard Set(allRules.map(\.id)).count == allRules.count else {
            throw AutomationStoreError.invalidDocument("Rule identifiers must be unique across all presets.")
        }
        for rule in allRules {
            guard UUID(uuidString: rule.targetID) != nil, rule.activatedAt.timeIntervalSince1970.isFinite else {
                throw AutomationStoreError.invalidDocument("A rule has an invalid target identifier or activation date.")
            }
            switch rule.trigger {
            case .appearance: break
            case let .daily(hour, minute):
                guard (0...23).contains(hour), (0...59).contains(minute) else {
                    throw AutomationStoreError.invalidDocument("A daily rule has an invalid local time.")
                }
            case let .solarAltitude(degrees, _):
                guard degrees.isFinite, (-90...90).contains(degrees) else {
                    throw AutomationStoreError.invalidDocument("A solar altitude must be finite and within -90...90 degrees.")
                }
            }
        }
    }
}

public struct AutomationAppearanceChange: Sendable, Equatable {
    public let appearance: AutomationAppearance
    public let at: Date
    public init(appearance: AutomationAppearance, at: Date) {
        self.appearance = appearance
        self.at = at
    }
}

public struct AutomationOccurrence: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let ruleID: UUID
    public let targetID: String
    public let scheduledAt: Date
    public let ruleIndex: Int
    /// Stable across coordinate micro-adjustments that move a solar time by seconds.
    public let solarEventID: String?
    public let alignmentRequestID: UUID?

    public init(ruleID: UUID, targetID: String, scheduledAt: Date, ruleIndex: Int, solarEventID: String? = nil,
                alignmentRequestID: UUID? = nil) {
        self.id = alignmentRequestID.map { "alignment:\($0.uuidString.lowercased())" }
            ?? "\(ruleID.uuidString.lowercased()):\(String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), scheduledAt.timeIntervalSince1970))"
        self.ruleID = ruleID
        self.targetID = targetID
        self.scheduledAt = scheduledAt
        self.ruleIndex = ruleIndex
        self.solarEventID = solarEventID
        self.alignmentRequestID = alignmentRequestID
    }
}

public enum AutomationOutcome: String, Codable, Sendable {
    case applied, skipped, failed, uncertain
}

public struct AutomationExecutionResult: Codable, Sendable, Equatable {
    public var occurrence: AutomationOccurrence
    public var outcome: AutomationOutcome
    public var completedAt: Date
    public var message: String?

    public init(occurrence: AutomationOccurrence, outcome: AutomationOutcome,
                completedAt: Date = Date(), message: String? = nil) {
        self.occurrence = occurrence
        self.outcome = outcome
        self.completedAt = completedAt
        self.message = message
    }
}

/// Written only by the agent. GUI edits never replace this checkpoint file.
public enum AutomationResourceRecoveryPhase: String, Codable, Sendable {
    case repairing, paused
}

/// Agent-owned recovery authority and a persistent stop on resource failures.
/// A pause survives restart and unrelated settings changes without modifying
/// the user's rules. A new explicit resume request is the only release.
public struct AutomationResourceRecovery: Codable, Sendable, Equatable {
    public var phase: AutomationResourceRecoveryPhase
    public let targetID: String
    public let alignmentRequestID: UUID?
    public var updatedAt: Date
    public var message: String?

    public init(phase: AutomationResourceRecoveryPhase, targetID: String,
                alignmentRequestID: UUID?, updatedAt: Date, message: String? = nil) {
        self.phase = phase; self.targetID = targetID
        self.alignmentRequestID = alignmentRequestID; self.updatedAt = updatedAt; self.message = message
    }
}

/// Retain the one-repair budget and any committed refresh warning through a
/// busy activation, without treating a successful restoration as a pause.
public struct AutomationResourceRepairReceipt: Codable, Sendable, Equatable {
    public let occurrenceID: String
    public let completedAt: Date
    public let reloadWarning: String?
    public init(occurrenceID: String, completedAt: Date, reloadWarning: String? = nil) {
        self.occurrenceID = occurrenceID; self.completedAt = completedAt; self.reloadWarning = reloadWarning
    }
}

public struct AutomationRuntime: Codable, Sendable, Equatable {
    public static let currentVersion = 4
    public var version: Int
    public var revision: UInt64
    public var lastCheckedAt: Date?
    public var observedAppearance: AutomationAppearance?
    public var lastSeenDocumentRevision: UInt64?
    /// A busy backend has not started this write. It may be reconsidered safely
    /// after restart, unlike a pending occurrence whose terminal outcome is unknown.
    public var deferredOccurrence: AutomationOccurrence?
    /// Persist before starting a write. A crash leaves an uncertain result, not a retry.
    public var pendingOccurrence: AutomationOccurrence?
    public var recentResults: [AutomationExecutionResult]
    public var updatedAt: Date?
    /// A service-level error without a rule occurrence (for example malformed
    /// settings) remains visible to the manager until a successful re-evaluation.
    public var failureMessage: String?
    public var failureAt: Date?
    public var locationState: AutomationLocationState
    public var consumedSolarIDs: [String]
    public var handledManualRequestID: UUID?
    public var alignment: AutomationAlignmentState?
    public var resourceRecovery: AutomationResourceRecovery?
    public var lastResourceRepair: AutomationResourceRepairReceipt?

    public init(version: Int = currentVersion, revision: UInt64 = 0,
                lastCheckedAt: Date? = nil, observedAppearance: AutomationAppearance? = nil,
                lastSeenDocumentRevision: UInt64? = nil, deferredOccurrence: AutomationOccurrence? = nil,
                pendingOccurrence: AutomationOccurrence? = nil,
                recentResults: [AutomationExecutionResult] = [], updatedAt: Date? = nil,
                failureMessage: String? = nil, failureAt: Date? = nil,
                locationState: AutomationLocationState = AutomationLocationState(), consumedSolarIDs: [String] = [],
                handledManualRequestID: UUID? = nil, alignment: AutomationAlignmentState? = nil,
                resourceRecovery: AutomationResourceRecovery? = nil,
                lastResourceRepair: AutomationResourceRepairReceipt? = nil) {
        self.version = version
        self.revision = revision
        self.lastCheckedAt = lastCheckedAt
        self.observedAppearance = observedAppearance
        self.lastSeenDocumentRevision = lastSeenDocumentRevision
        self.deferredOccurrence = deferredOccurrence
        self.pendingOccurrence = pendingOccurrence
        self.recentResults = recentResults
        self.updatedAt = updatedAt
        self.failureMessage = failureMessage
        self.failureAt = failureAt
        self.locationState = locationState
        self.consumedSolarIDs = consumedSolarIDs
        self.handledManualRequestID = handledManualRequestID
        self.alignment = alignment
        self.resourceRecovery = resourceRecovery
        self.lastResourceRepair = lastResourceRepair
    }

    private enum CodingKeys: String, CodingKey {
        case version, revision, lastCheckedAt, observedAppearance, lastSeenDocumentRevision,
             deferredOccurrence, pendingOccurrence, recentResults, updatedAt, failureMessage, failureAt,
             locationState, consumedSolarIDs, handledManualRequestID, alignment, resourceRecovery, lastResourceRepair
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let stored = try values.decode(Int.self, forKey: .version)
        guard (1...Self.currentVersion).contains(stored) else { throw AutomationStoreError.unsupportedVersion(stored) }
        version = Self.currentVersion
        revision = try values.decode(UInt64.self, forKey: .revision)
        lastCheckedAt = try values.decodeIfPresent(Date.self, forKey: .lastCheckedAt)
        observedAppearance = try values.decodeIfPresent(AutomationAppearance.self, forKey: .observedAppearance)
        lastSeenDocumentRevision = try values.decodeIfPresent(UInt64.self, forKey: .lastSeenDocumentRevision)
        deferredOccurrence = try values.decodeIfPresent(AutomationOccurrence.self, forKey: .deferredOccurrence)
        pendingOccurrence = try values.decodeIfPresent(AutomationOccurrence.self, forKey: .pendingOccurrence)
        recentResults = try values.decode([AutomationExecutionResult].self, forKey: .recentResults)
        updatedAt = try values.decodeIfPresent(Date.self, forKey: .updatedAt)
        failureMessage = try values.decodeIfPresent(String.self, forKey: .failureMessage)
        failureAt = try values.decodeIfPresent(Date.self, forKey: .failureAt)
        locationState = stored == 1 ? AutomationLocationState() : try values.decode(AutomationLocationState.self, forKey: .locationState)
        consumedSolarIDs = stored == 1 ? [] : try values.decode([String].self, forKey: .consumedSolarIDs)
        handledManualRequestID = try values.decodeIfPresent(UUID.self, forKey: .handledManualRequestID)
        alignment = stored < 3 ? nil : try values.decodeIfPresent(AutomationAlignmentState.self, forKey: .alignment)
        resourceRecovery = stored < 4 ? nil : try values.decodeIfPresent(AutomationResourceRecovery.self, forKey: .resourceRecovery)
        lastResourceRepair = stored < 4 ? nil : try values.decodeIfPresent(AutomationResourceRepairReceipt.self, forKey: .lastResourceRepair)
        try validate()
    }

    public func hasProcessed(_ occurrence: AutomationOccurrence) -> Bool {
        if let requestID = occurrence.alignmentRequestID {
            return pendingOccurrence?.id == occurrence.id
                || (alignment?.requestID == requestID && alignment?.phase.isTerminal == true)
                || recentResults.contains { $0.occurrence.id == occurrence.id }
        }
        return pendingOccurrence?.id == occurrence.id || recentResults.contains { $0.occurrence.id == occurrence.id }
            || occurrence.solarEventID.map { consumedSolarIDs.contains($0) || pendingOccurrence?.solarEventID == $0 } == true
    }

    public mutating func record(_ result: AutomationExecutionResult) {
        recentResults.removeAll { $0.occurrence.id == result.occurrence.id }
        recentResults.append(result)
        recentResults = Array(recentResults.suffix(20))
        if let identity = result.occurrence.solarEventID { consumeSolar(identity) }
        if pendingOccurrence?.id == result.occurrence.id { pendingOccurrence = nil }
        if deferredOccurrence?.id == result.occurrence.id { deferredOccurrence = nil }
        if let requestID = result.occurrence.alignmentRequestID, alignment?.requestID == requestID {
            alignment?.phase = switch result.outcome {
            case .applied: .applied
            case .skipped: .unchanged
            case .failed: .failed
            case .uncertain: .uncertain
            }
            alignment?.waitingReason = nil
            alignment?.updatedAt = result.completedAt
            alignment?.message = result.message
        }
    }

    public mutating func consumeSolar(_ identity: String) {
        consumedSolarIDs.removeAll { $0 == identity }
        consumedSolarIDs.append(identity)
        consumedSolarIDs = Array(consumedSolarIDs.suffix(512))
    }

    public func validate() throws {
        guard version == Self.currentVersion else { throw AutomationStoreError.unsupportedVersion(version) }
        try locationState.validate()
        if let receipt = lastResourceRepair {
            guard !receipt.occurrenceID.isEmpty, receipt.occurrenceID.utf8.count <= 256,
                  receipt.completedAt.timeIntervalSince1970.isFinite,
                  (receipt.reloadWarning?.utf8.count ?? 0) <= 8192 else {
                throw AutomationStoreError.invalidDocument("Invalid automatic resource restoration receipt.")
            }
        }
        if let recovery = resourceRecovery {
            guard UUID(uuidString: recovery.targetID)?.uuidString == recovery.targetID,
                  recovery.updatedAt.timeIntervalSince1970.isFinite,
                  (recovery.message?.utf8.count ?? 0) <= 8192,
                  recovery.phase != .paused || recovery.message?.isEmpty == false,
                  recovery.phase != .repairing || pendingOccurrence?.targetID == recovery.targetID else {
                throw AutomationStoreError.invalidDocument("Invalid automatic resource recovery checkpoint.")
            }
        }
        if let alignment {
            guard alignment.updatedAt.timeIntervalSince1970.isFinite,
                  alignment.targetID.map({ UUID(uuidString: $0) != nil }) != false,
                  (alignment.message?.utf8.count ?? 0) <= 8192,
                  alignment.waitingReason == nil || alignment.phase == .waiting else {
                throw AutomationStoreError.invalidDocument("Invalid preset alignment checkpoint.")
            }
            if alignment.phase == .applying,
               pendingOccurrence?.alignmentRequestID != alignment.requestID {
                throw AutomationStoreError.invalidDocument("An applying alignment requires its pending writer checkpoint.")
            }
        }
        if let requestID = pendingOccurrence?.alignmentRequestID,
           alignment?.requestID != requestID || alignment?.phase != .applying {
            throw AutomationStoreError.invalidDocument("An alignment writer requires its matching progress checkpoint.")
        }
        guard consumedSolarIDs.count <= 512, Set(consumedSolarIDs).count == consumedSolarIDs.count,
              consumedSolarIDs.allSatisfy({ $0.hasPrefix("solar:") && $0.utf8.count <= 256 }) else {
            throw AutomationStoreError.invalidDocument("Invalid solar event history.")
        }
        guard [lastCheckedAt, updatedAt, failureAt].compactMap({ $0 }).allSatisfy({ $0.timeIntervalSince1970.isFinite }),
              recentResults.count <= 128, (failureMessage?.utf8.count ?? 0) <= 8192 else {
            throw AutomationStoreError.invalidDocument("Invalid automation runtime checkpoint.")
        }
        let occurrences = recentResults.map(\.occurrence) + [pendingOccurrence, deferredOccurrence].compactMap { $0 }
        for occurrence in occurrences {
            guard UUID(uuidString: occurrence.targetID) != nil,
                  occurrence.scheduledAt.timeIntervalSince1970.isFinite,
                  (0..<128).contains(occurrence.ruleIndex), occurrence.id.utf8.count <= 256,
                  occurrence.solarEventID.map({ $0.hasPrefix("solar:\(occurrence.ruleID.uuidString.lowercased()):") && $0.utf8.count <= 256 }) != false,
                  occurrence.id == AutomationOccurrence(ruleID: occurrence.ruleID,
                    targetID: occurrence.targetID, scheduledAt: occurrence.scheduledAt,
                    ruleIndex: occurrence.ruleIndex, alignmentRequestID: occurrence.alignmentRequestID).id else {
                throw AutomationStoreError.invalidDocument("Invalid automation occurrence checkpoint.")
            }
        }
        guard recentResults.allSatisfy({ $0.completedAt.timeIntervalSince1970.isFinite && ($0.message?.utf8.count ?? 0) <= 8192 }) else {
            throw AutomationStoreError.invalidDocument("Invalid automation execution result.")
        }
    }
}

public enum AutomationStoreError: Error, LocalizedError, Sendable, Equatable {
    case unsupportedVersion(Int)
    case invalidDocument(String)
    case revisionConflict
    case unsafePath
    case lockUnavailable
    case io(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let version): "Unsupported automation document version: \(version)."
        case .invalidDocument(let message): message
        case .revisionConflict: "Automation settings changed in another process. Reload before saving."
        case .unsafePath: "Automation storage contains a symbolic link or an unexpected file type."
        case .lockUnavailable: "Automation storage is busy. Try again after the current save finishes."
        case .io(let message): "Automation storage failed: \(message)"
        }
    }
}
