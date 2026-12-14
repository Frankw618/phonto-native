import Foundation
import Testing
@testable import PhontoCore

private let alignmentTarget = "11111111-0000-5000-8000-000000000001"
private let alignmentOther = "11111111-0000-5000-8000-000000000002"
private func alignmentDate(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }

@Test func automationAlignmentUsesLatestPastTimeAcrossActivationAndMidnight() throws {
    let now = alignmentDate("2026-10-17T16:30:00Z")
    let morning = AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: alignmentTarget, activatedAt: now)
    let evening = AutomationRule(trigger: .daily(hour: 22, minute: 15), targetID: alignmentOther, activatedAt: now)
    var document = AutomationDocument(globalEnabled: true, activatedAt: now, rules: [morning, evening])
    let scheduler = AutomationScheduler(timeZone: TimeZone(secondsFromGMT: 0)!)
    #expect(scheduler.latestDue(document: document, after: now.addingTimeInterval(-86400), through: now) == nil)
    #expect(scheduler.currentTarget(document: document, at: now, appearance: .light)?.ruleID == morning.id)
    let exact = alignmentDate("2026-10-17T22:15:00Z")
    #expect(scheduler.currentTarget(document: document, at: exact, appearance: .light)?.ruleID == evening.id)
    let overnight = try #require(scheduler.currentTarget(document: document,
        at: alignmentDate("2026-10-18T02:00:00Z"), appearance: .light))
    #expect(overnight.ruleID == evening.id && overnight.scheduledAt == exact)
    document.rules.insert(AutomationRule(trigger: .daily(hour: 22, minute: 15), targetID: alignmentTarget), at: 0)
    #expect(scheduler.currentTarget(document: document, at: exact, appearance: .light)?.ruleID == document.rules[0].id)
}

@Test func automationAlignmentPrefersTimedRulesAndFallsBackToMatchingAppearance() throws {
    let now = alignmentDate("2026-10-17T16:30:00Z")
    let dark = AutomationRule(trigger: .appearance(.dark), targetID: alignmentOther)
    let timed = AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: alignmentTarget)
    var document = AutomationDocument(globalEnabled: true, rules: [dark, timed])
    let scheduler = AutomationScheduler(timeZone: TimeZone(secondsFromGMT: 0)!)
    #expect(scheduler.currentTarget(document: document, at: now, appearance: .dark)?.ruleID == timed.id)
    document.rules.remove(at: 1)
    #expect(scheduler.currentTarget(document: document, at: now, appearance: .dark)?.ruleID == dark.id)
    #expect(scheduler.currentTarget(document: document, at: now, appearance: .light) == nil)
    document.rules.append(AutomationRule(trigger: .solarAltitude(degrees: -6, direction: .rising), targetID: alignmentTarget))
    #expect(scheduler.currentTarget(document: document, at: now, appearance: .dark)?.ruleID == dark.id)
    document.globalEnabled = false
    #expect(scheduler.currentTarget(document: document, at: now, appearance: .dark) == nil)
}

@Test func automationAlignmentSharesSolarCrossingsAndDSTCalendarPolicy() throws {
    let zone = TimeZone(identifier: "America/Los_Angeles")!
    let scheduler = AutomationScheduler(timeZone: zone)
    let day = alignmentDate("2026-10-17T19:00:00Z")
    let location = AutomationLocation(latitude: 32.7157, longitude: -117.1611, timeZoneIdentifier: zone.identifier)
    let crossing = try #require(SolarPositionCalculator().crossing(altitudeDegrees: -6,
        direction: .rising, on: day, location: location))
    let rule = AutomationRule(trigger: .solarAltitude(degrees: -6, direction: .rising), targetID: alignmentTarget)
    let document = AutomationDocument(globalEnabled: true, location: location, rules: [rule])
    #expect(scheduler.currentTarget(document: document, at: crossing, appearance: .light)?.scheduledAt == crossing)
    let spring = AutomationDocument(globalEnabled: true,
        rules: [AutomationRule(trigger: .daily(hour: 2, minute: 30), targetID: alignmentTarget)])
    #expect(scheduler.currentTarget(document: spring, at: alignmentDate("2026-03-08T10:00:00Z"),
        appearance: .light)?.scheduledAt == alignmentDate("2026-03-08T10:00:00Z"))
    let fall = AutomationDocument(globalEnabled: true,
        rules: [AutomationRule(trigger: .daily(hour: 1, minute: 30), targetID: alignmentTarget)])
    #expect(scheduler.currentTarget(document: fall, at: alignmentDate("2026-11-01T09:45:00Z"),
        appearance: .light)?.scheduledAt == alignmentDate("2026-11-01T08:30:00Z"))
}

@Test func automationAlignmentLegacyLoadCreatesNoIntentAndPreservesBytes() throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("phonto-alignment-migration-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
    let document = AutomationDocument(globalEnabled: true, rules: [
        AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: alignmentTarget)])
    var oldRules = try #require(try JSONSerialization.jsonObject(with: encoder.encode(document)) as? [String: Any])
    oldRules["version"] = 3
    var oldRuntime = try #require(try JSONSerialization.jsonObject(with: encoder.encode(AutomationRuntime())) as? [String: Any])
    oldRuntime["version"] = 2
    let rulesBytes = try JSONSerialization.data(withJSONObject: oldRules)
    let runtimeBytes = try JSONSerialization.data(withJSONObject: oldRuntime)
    try rulesBytes.write(to: root.appendingPathComponent("rules.json"))
    try runtimeBytes.write(to: root.appendingPathComponent("runtime.json"))
    let store = AutomationStore(directory: root)
    let loaded = try #require(try store.loadRules())
    #expect(loaded.alignmentRequest == nil)
    #expect(try store.loadRuntime()?.alignment == nil)
    #expect(try Data(contentsOf: root.appendingPathComponent("rules.json")) == rulesBytes)
    #expect(try Data(contentsOf: root.appendingPathComponent("runtime.json")) == runtimeBytes)
    #expect(try store.saveRules(loaded, expectedRevision: loaded.revision).alignmentRequest == nil)
}

@Test func automationAlignmentIntentSurvivesUnrelatedSaveAndClearsWhenDisabled() throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("phonto-alignment-save-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AutomationStore(directory: root)
    var document = AutomationDocument(globalEnabled: true, rules: [
        AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: alignmentTarget)])
    document.requestAlignment()
    let request = try #require(document.alignmentRequest)
    document = try store.saveRules(document, expectedRevision: nil)
    document.presets[0].name = "Renamed"
    document = try store.saveRules(document, expectedRevision: document.revision)
    #expect(document.alignmentRequest?.id == request.id)
    document.globalEnabled = false
    document = try store.saveRules(document, expectedRevision: document.revision)
    #expect(document.alignmentRequest == nil)
    document.globalEnabled = true
    document = try store.saveRules(document, expectedRevision: document.revision)
    #expect(document.alignmentRequest == nil)
    document.requestAlignment()
    #expect(document.alignmentRequest?.id != request.id)
}
