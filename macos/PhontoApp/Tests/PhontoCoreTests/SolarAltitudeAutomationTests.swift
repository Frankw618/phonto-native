import Foundation
import Testing
@testable import PhontoCore

private let altitudeTarget = "11111111-0000-5000-8000-000000000001"
private let altitudeOther = "11111111-0000-5000-8000-000000000002"
private let altitudeZone = TimeZone(identifier: "America/Los_Angeles")!
private let altitudeLocation = AutomationLocation(latitude: 32.7157, longitude: -117.1611,
    timeZoneIdentifier: altitudeZone.identifier)
private func altitudeDate(_ string: String) -> Date { ISO8601DateFormatter().date(from: string)! }
private let altitudeBaseline = altitudeDate("2026-01-01T00:00:00Z")

private func altitudeRule(_ direction: SolarDirection, degrees: Double = -6, target: String = altitudeTarget) -> AutomationRule {
    AutomationRule(trigger: .solarAltitude(degrees: degrees, direction: direction), targetID: target,
                   activatedAt: altitudeBaseline)
}

private func altitudeDocument(_ rules: [AutomationRule], location: AutomationLocation? = altitudeLocation) -> AutomationDocument {
    AutomationDocument(globalEnabled: true, activatedAt: altitudeBaseline, location: location, rules: rules)
}

private func altitudeFixture(_ name: String) throws -> Data {
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { root.deleteLastPathComponent() }
    return try Data(contentsOf: root.appendingPathComponent("tests/fixtures/protocol/automation/\(name)"))
}

private func altitudeDecoder() -> JSONDecoder {
    let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
    return decoder
}

@Test func solarAltitudeSchemaRoundTripsAndSharesLocationEligibility() throws {
    let document = try altitudeDecoder().decode(AutomationDocument.self,
        from: altitudeFixture("rules-v6-solar-altitude.json"))
    #expect(document.version == 6 && document.rules.count == 2)
    #expect(document.rules[0].trigger == .solarAltitude(degrees: -6, direction: .falling))
    #expect(document.rules[1].trigger == .daily(hour: 7, minute: 30))
    #expect(document.rules[0].trigger.isSolar && !document.rules[1].trigger.isSolar)
    #expect(!AutomationTrigger.appearance(.dark).isSolar)
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
    #expect(try altitudeDecoder().decode(AutomationDocument.self, from: encoder.encode(document)) == document)
    var enabled = document
    enabled.globalEnabled = true; enabled.autoUpdateLocation = true
    #expect(AutomationLocationPolicy.needsAutomaticLocation(enabled))
    enabled.activePresetID = nil
    #expect(!AutomationLocationPolicy.needsAutomaticLocation(enabled))
}

@Test func solarAltitudeValidationRejectsInvalidAnglesDirectionsAndMislabelledVersions() throws {
    for degrees in [Double.nan, Double.infinity, -.infinity, -90.001, 90.001] {
        let document = altitudeDocument([altitudeRule(.rising, degrees: degrees)])
        #expect(throws: AutomationStoreError.self) { try document.validate() }
    }
    for degrees in [-90.0, 0, 90] {
        try altitudeDocument([altitudeRule(.rising, degrees: degrees)]).validate()
    }
    let original = try #require(try JSONSerialization.jsonObject(with: altitudeFixture("rules-v6-solar-altitude.json")) as? [String: Any])
    for version in [5, 7] {
        var object = original; object["version"] = version
        let data = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: AutomationStoreError.self) { try altitudeDecoder().decode(AutomationDocument.self, from: data) }
    }
    var object = original
    var presets = try #require(object["presets"] as? [[String: Any]])
    var rules = try #require(presets[0]["rules"] as? [[String: Any]])
    rules[0]["trigger"] = ["solarAltitude": ["degrees": -6, "direction": "sideways"]]
    presets[0]["rules"] = rules; object["presets"] = presets
    let data = try JSONSerialization.data(withJSONObject: object)
    #expect(throws: DecodingError.self) { try altitudeDecoder().decode(AutomationDocument.self, from: data) }
}

@Test(arguments: [5, 6]) func retiredSolarOffsetRulesAreRejectedInsteadOfConverted(version: Int) throws {
    var object = try #require(try JSONSerialization.jsonObject(with: altitudeFixture("rules-v6-solar-altitude.json")) as? [String: Any])
    object["version"] = version
    var presets = try #require(object["presets"] as? [[String: Any]])
    var rules = try #require(presets[0]["rules"] as? [[String: Any]])
    rules[0]["trigger"] = ["solar": ["event": "sunset", "offsetMinutes": -45]]
    presets[0]["rules"] = rules; object["presets"] = presets
    let data = try JSONSerialization.data(withJSONObject: object)
    #expect(throws: DecodingError.self) { try altitudeDecoder().decode(AutomationDocument.self, from: data) }
}

@Test func readingV5ClockRulesPreservesBytesUntilAnExplicitV6Save() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("phonto-altitude-rules-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("rules.json")
    let bytes = try altitudeFixture("rules-v5.json")
    try bytes.write(to: file)
    let store = AutomationStore(directory: root)
    var document = try #require(try store.loadRules())
    #expect(document.version == 6 && document.alignmentRequest == nil)
    #expect(try Data(contentsOf: file) == bytes)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["rules.json"])
    document.rules[0].trigger = .solarAltitude(degrees: 8.25, direction: .falling)
    let savedAt = altitudeDate("2026-10-18T10:00:00Z")
    let saved = try store.saveRules(document, expectedRevision: document.revision, now: savedAt)
    #expect(saved.rules[0].activatedAt == savedAt && saved.alignmentRequest == nil)
    let encoded = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    #expect(encoded["version"] as? Int == 6)
    #expect(try store.loadRules() == saved)
}

@Test func altitudeSchedulerFollowsBothDirectionsAndCoalescesAcrossDays() throws {
    let calculator = SolarPositionCalculator(), scheduler = AutomationScheduler(timeZone: altitudeZone)
    let day = altitudeDate("2026-10-17T19:00:00Z")
    let rising = try #require(calculator.crossing(altitudeDegrees: -6, direction: .rising, on: day, location: altitudeLocation))
    let falling = try #require(calculator.crossing(altitudeDegrees: -6, direction: .falling, on: day, location: altitudeLocation))
    let morning = altitudeRule(.rising), evening = altitudeRule(.falling, target: altitudeOther)
    let document = altitudeDocument([morning, evening])
    #expect(rising < falling)
    #expect(scheduler.nextOccurrence(document: document, after: rising.addingTimeInterval(-1))?.scheduledAt == rising)
    #expect(scheduler.nextOccurrence(document: document, after: rising)?.scheduledAt == falling)
    #expect(scheduler.currentTarget(document: document, at: rising, appearance: .dark)?.ruleID == morning.id)
    #expect(scheduler.currentTarget(document: document, at: falling, appearance: .light)?.ruleID == evening.id)
    let due = try #require(scheduler.latestDue(document: document, after: rising.addingTimeInterval(-172800), through: falling))
    #expect(due.ruleID == evening.id && due.scheduledAt == falling)
    #expect(due.solarEventID?.hasSuffix(":2026-10-17:altitude-falling") == true)
    #expect(scheduler.latestDue(document: document, after: falling, through: falling.addingTimeInterval(1)) == nil)
    let next = try #require(scheduler.nextOccurrence(document: document, after: falling))
    #expect(next.ruleID == morning.id && next.solarEventID != due.solarEventID)
    #expect(next.solarEventID?.hasSuffix(":2026-10-18:altitude-rising") == true)
    #expect(scheduler.currentTarget(document: document, at: next.scheduledAt.addingTimeInterval(-1), appearance: .dark)?.ruleID == evening.id)
}

@Test(arguments: ["2026-03-08T19:00:00Z", "2026-11-01T20:00:00Z"])
func altitudeOccurrencesUseTheActualDSTCalendarDay(dayString: String) throws {
    let day = altitudeDate(dayString)
    var calendar = Calendar(identifier: .gregorian); calendar.timeZone = altitudeZone
    let interval = try #require(calendar.dateInterval(of: .day, for: day))
    #expect(interval.duration == (dayString.contains("03-08") ? 23 : 25) * 3600)
    let scheduler = AutomationScheduler(timeZone: altitudeZone)
    for direction in SolarDirection.allCases {
        let document = altitudeDocument([altitudeRule(direction)])
        let next = try #require(scheduler.nextOccurrence(document: document, after: interval.start.addingTimeInterval(-1)))
        #expect(interval.contains(next.scheduledAt))
        #expect(scheduler.latestDue(document: document, after: interval.start, through: interval.end)?.id == next.id)
    }
}

@Test func missingOrUnreachableSolarCrossingsDoNotInventATrigger() throws {
    let rule = altitudeRule(.falling)
    let scheduler = AutomationScheduler(timeZone: altitudeZone)
    #expect(scheduler.nextOccurrence(document: altitudeDocument([rule], location: nil), after: altitudeDate("2026-10-17T19:00:00Z")) == nil)
    let unreachable = altitudeRule(.rising, degrees: 90)
    let dark = AutomationRule(trigger: .appearance(.dark), targetID: altitudeOther, activatedAt: altitudeBaseline)
    let document = altitudeDocument([unreachable, dark])
    let now = altitudeDate("2026-10-17T19:00:00Z")
    #expect(scheduler.nextOccurrence(document: document, after: now) == nil)
    #expect(scheduler.currentTarget(document: document, at: now, appearance: .dark)?.ruleID == dark.id)
    let polar = AutomationLocation(latitude: 78.2186, longitude: 15.64007, timeZoneIdentifier: "Arctic/Longyearbyen")
    let summer = altitudeDate("2026-06-21T12:00:00Z")
    #expect(SolarPositionCalculator().crossing(altitudeDegrees: -6, direction: .falling, on: summer, location: polar) == nil)
    let future = try #require(AutomationScheduler(timeZone: polar.timeZone!).nextOccurrence(
        document: altitudeDocument([rule], location: polar), after: summer))
    #expect(future.scheduledAt > summer.addingTimeInterval(86400))
}

@Test func altitudeRuleAndLocationEditsResetOnlyTheirRelevantBaselines() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("phonto-altitude-baselines-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AutomationStore(directory: root)
    let active = AutomationPreset(name: "Active", rules: [altitudeRule(.rising),
        AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: altitudeTarget, activatedAt: altitudeBaseline)])
    let inactive = AutomationPreset(name: "Inactive", rules: [altitudeRule(.falling)])
    var document = try store.saveRules(AutomationDocument(globalEnabled: true, location: altitudeLocation,
        presets: [active, inactive], activePresetID: active.id), expectedRevision: nil, now: altitudeBaseline)
    document.presets[0].name = "Renamed"
    document = try store.saveRules(document, expectedRevision: document.revision, now: altitudeBaseline.addingTimeInterval(10))
    #expect(document.presets.flatMap(\.rules).allSatisfy { $0.activatedAt == altitudeBaseline })
    document.presets[0].rules[0].trigger = .solarAltitude(degrees: 3.5, direction: .rising)
    let edited = altitudeBaseline.addingTimeInterval(20)
    document = try store.saveRules(document, expectedRevision: document.revision, now: edited)
    #expect(document.rules[0].activatedAt == edited && document.rules[1].activatedAt == altitudeBaseline)
    document.location?.longitude -= 1
    let moved = altitudeBaseline.addingTimeInterval(30)
    document = try store.saveRules(document, expectedRevision: document.revision, now: moved)
    #expect(document.rules[0].activatedAt == moved && document.presets[1].rules[0].activatedAt == moved)
    #expect(document.rules[1].activatedAt == altitudeBaseline && document.alignmentRequest == nil)
}
