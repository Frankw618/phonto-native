import Foundation
import PhontoCore
import Testing
@testable import PhontoManager

private let solarTimelineTargetID = "11111111-2222-4333-8444-555555555555"

struct SolarTimelineDraftTests {
    @Test func newSolarDraftStartsAtTheFallingSunsetAltitude() {
        var draft = AutomationRuleDraft()
        #expect(draft.kind == .daily)
        #expect(draft.solarAltitudeDegrees == -0.833 && draft.solarDirection == .falling)
        draft.targetID = solarTimelineTargetID
        draft.kind = .solar
        #expect(draft.rule?.trigger == .solarAltitude(degrees: -0.833, direction: .falling))
        let preset = AutomationPresetDraft(name: "New preset", mode: .create)
        #expect(preset.rules.count == 1 && preset.rules[0].solarAltitudeDegrees == -0.833)
    }

    @Test func savedAltitudeAndDirectionRemainExactUntilTheUserChangesThem() {
        for direction in SolarDirection.allCases {
            for degrees in [-90.0, -18, -12, -6, -0.833, 0, 17.25, 90] {
                let saved = AutomationRule(trigger: .solarAltitude(degrees: degrees, direction: direction),
                    targetID: solarTimelineTargetID)
                let draft = AutomationRuleDraft(rule: saved)
                #expect(draft.kind == .solar && draft.solarAltitudeDegrees == degrees && draft.solarDirection == direction)
                #expect(draft.id == saved.id && draft.targetID == saved.targetID)
                #expect(draft.rule?.id == saved.id && draft.rule?.trigger == saved.trigger)
                #expect(draft.rule?.targetID == saved.targetID)
            }
        }
    }

    @Test func presetEditingPreservesEverySolarRuleAndItsIdentity() {
        let rules = [-18.0, -6, -0.833, 0, 17.25].enumerated().map { index, degrees in
            AutomationRule(trigger: .solarAltitude(degrees: degrees,
                direction: index.isMultiple(of: 2) ? .rising : .falling), targetID: solarTimelineTargetID)
        }
        let original = AutomationPreset(name: "Original", rules: rules)
        let draft = AutomationPresetDraft(id: original.id, name: "Renamed", mode: .edit,
            rules: original.rules.map { AutomationRuleDraft(rule: $0) })
        #expect(draft.id == original.id && draft.rules.count == original.rules.count)
        for (source, edited) in zip(original.rules, draft.rules) {
            #expect(edited.id == source.id)
            #expect(edited.rule?.trigger == source.trigger && edited.targetID == source.targetID)
        }
        #expect(original.rules == rules && original.name == "Original")
    }

    @Test func changingTriggerKindsPreservesTheSolarSelection() {
        var draft = AutomationRuleDraft()
        draft.targetID = solarTimelineTargetID
        draft.kind = .solar
        draft.solarAltitudeDegrees = -7.125
        draft.solarDirection = .rising
        draft.kind = .daily
        #expect(draft.rule?.trigger == .daily(hour: 9, minute: 0))
        draft.kind = .appearance
        #expect(draft.rule?.trigger == .appearance(.dark))
        draft.kind = .solar
        #expect(draft.rule?.trigger == .solarAltitude(degrees: -7.125, direction: .rising))
    }

    @Test func altitudeValidationRejectsNonfiniteAndOutOfRangeValues() {
        var draft = AutomationRuleDraft()
        draft.targetID = solarTimelineTargetID
        draft.kind = .solar
        for degrees in [-90.0, 90] {
            draft.solarAltitudeDegrees = degrees
            #expect(draft.rule?.trigger == .solarAltitude(degrees: degrees, direction: .falling))
        }
        for degrees in [-Double.infinity, .nan, -90.001, 90.001, .infinity] {
            draft.solarAltitudeDegrees = degrees
            #expect(draft.rule == nil)
        }
        draft.solarAltitudeDegrees = 0
        #expect(draft.rule != nil)
    }
}
