import Foundation
import PhontoCore

/// An isolated preset snapshot. Global location settings have their own draft.
struct AutomationPresetDraft: Identifiable, Equatable {
    enum Mode: Equatable { case create, edit }
    let id: UUID
    /// Reopening the same preset creates a new save authority for that sheet.
    let editorSessionID = UUID()
    var name: String
    let mode: Mode
    var rules: [AutomationRuleDraft]
    let baseRevision: UInt64?

    init(id: UUID = UUID(), name: String = "", mode: Mode,
         rules: [AutomationRuleDraft] = [AutomationRuleDraft()], baseRevision: UInt64? = nil) {
        self.id = id; self.name = name; self.mode = mode; self.rules = rules
        self.baseRevision = baseRevision
    }

    var isValid: Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && name.count <= 80 && name.utf8.count <= 512
            && rules.count <= 128 && rules.allSatisfy { $0.rule != nil }
    }
}

/// Shared settings stay local until Save, independently of every preset.
struct AutomationLocationDraft: Identifiable, Equatable {
    let id: UUID
    var autoUpdateLocation: Bool
    var location: AutomationLocation?
    let baseRevision: UInt64?

    init(id: UUID = UUID(), autoUpdateLocation: Bool = false,
         location: AutomationLocation? = nil, baseRevision: UInt64? = nil) {
        self.id = id; self.autoUpdateLocation = autoUpdateLocation
        self.location = location; self.baseRevision = baseRevision
    }

    var isValid: Bool { location?.isValid != false }
}

struct AutomationRuleDraft: Identifiable, Equatable {
    enum Kind: String, CaseIterable { case appearance, daily, solar }
    let id: UUID
    var kind: Kind
    var appearance: AutomationAppearance
    var hour: Int
    var minute: Int
    var solarAltitudeDegrees: Double
    var solarDirection: SolarDirection
    var targetID: String

    init(rule: AutomationRule? = nil) {
        id = rule?.id ?? UUID()
        kind = .daily; appearance = .dark; hour = 9; minute = 0
        solarAltitudeDegrees = -0.833; solarDirection = .falling; targetID = rule?.targetID ?? ""
        if let rule {
            switch rule.trigger {
            case .appearance(let value): kind = .appearance; appearance = value
            case .daily(let h, let m): kind = .daily; hour = h; minute = m
            case .solarAltitude(let degrees, let direction):
                kind = .solar; solarAltitudeDegrees = degrees; solarDirection = direction
            }
        }
    }

    var rule: AutomationRule? {
        guard UUID(uuidString: targetID) != nil else { return nil }
        let trigger: AutomationTrigger
        switch kind {
        case .appearance: trigger = .appearance(appearance)
        case .daily:
            guard (0...23).contains(hour), (0...59).contains(minute) else { return nil }
            trigger = .daily(hour: hour, minute: minute)
        case .solar:
            guard solarAltitudeDegrees.isFinite, (-90...90).contains(solarAltitudeDegrees) else { return nil }
            trigger = .solarAltitude(degrees: solarAltitudeDegrees, direction: solarDirection)
        }
        return AutomationRule(id: id, trigger: trigger, targetID: targetID)
    }
}
