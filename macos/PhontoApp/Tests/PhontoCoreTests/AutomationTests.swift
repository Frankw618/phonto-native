import Darwin
import Foundation
import Testing
@testable import PhontoCore

private let automationTarget = "11111111-0000-5000-8000-000000000001"
private let automationOtherTarget = "11111111-0000-5000-8000-000000000002"
private func automationDate(_ value: String) -> Date {
    ISO8601DateFormatter().date(from: value)!
}
private func automationRule(_ trigger: AutomationTrigger, target: String = automationTarget,
                            activated: Date = automationDate("2026-01-01T00:00:00Z")) -> AutomationRule {
    AutomationRule(trigger: trigger, targetID: target, activatedAt: activated)
}
private func automationDocument(_ rules: [AutomationRule], location: AutomationLocation? = nil) -> AutomationDocument {
    AutomationDocument(globalEnabled: true, activatedAt: automationDate("2026-01-01T00:00:00Z"),
                       location: location, rules: rules)
}
private func automationTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("phonto-automation-test-\(UUID())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Test func automationCoalescesRecoveryAndUsesSavedRuleOrderForTies() throws {
    let scheduler = AutomationScheduler(timeZone: TimeZone(secondsFromGMT: 0)!)
    let first = automationRule(.daily(hour: 7, minute: 0))
    let second = automationRule(.daily(hour: 18, minute: 0), target: automationOtherTarget)
    let sameTime = automationRule(.daily(hour: 18, minute: 0))
    let document = automationDocument([first, second, sameTime])
    let result = try #require(scheduler.latestDue(document: document,
        after: automationDate("2026-10-15T06:00:00Z"), through: automationDate("2026-10-17T20:00:00Z")))
    #expect(result.ruleID == second.id)
    #expect(result.scheduledAt == automationDate("2026-10-17T18:00:00Z"))
    #expect(scheduler.latestDue(document: document, after: result.scheduledAt,
                               through: result.scheduledAt.addingTimeInterval(60)) == nil)
}

@Test func automationActivationDoesNotReplayAndAppearanceNeedsTransition() throws {
    let now = automationDate("2026-10-17T08:00:00Z")
    let dark = automationRule(.appearance(.dark), activated: now)
    let daily = automationRule(.daily(hour: 7, minute: 0), activated: now)
    var document = automationDocument([dark, daily])
    let scheduler = AutomationScheduler(timeZone: TimeZone(secondsFromGMT: 0)!)
    #expect(scheduler.latestDue(document: document, after: now.addingTimeInterval(-7200), through: now) == nil)
    #expect(scheduler.latestDue(document: document, after: now, through: now.addingTimeInterval(10)) == nil)
    let change = AutomationAppearanceChange(appearance: .dark, at: now.addingTimeInterval(10))
    #expect(scheduler.latestDue(document: document, after: now, through: change.at,
                               appearanceChange: change)?.ruleID == dark.id)
    document.globalEnabled = false
    #expect(scheduler.latestDue(document: document, after: now, through: change.at,
                               appearanceChange: change) == nil)
}

@Test func automationDSTMissingTimeAdvancesAndRepeatedTimeOccursOnlyOnce() throws {
    let scheduler = AutomationScheduler(timeZone: TimeZone(identifier: "America/Los_Angeles")!)
    let missing = automationDocument([automationRule(.daily(hour: 2, minute: 30))])
    let spring = try #require(scheduler.nextOccurrence(document: missing,
        after: automationDate("2026-03-08T08:00:00Z")))
    #expect(spring.scheduledAt == automationDate("2026-03-08T10:00:00Z"))
    let repeated = automationDocument([automationRule(.daily(hour: 1, minute: 30))])
    let fall = try #require(scheduler.nextOccurrence(document: repeated,
        after: automationDate("2026-11-01T07:00:00Z")))
    #expect(fall.scheduledAt == automationDate("2026-11-01T08:30:00Z"))
    #expect(scheduler.latestDue(document: repeated, after: fall.scheduledAt,
        through: automationDate("2026-11-01T10:00:00Z")) == nil)
    #expect(scheduler.nextOccurrence(document: repeated, after: fall.scheduledAt)?.scheduledAt
        == automationDate("2026-11-02T09:30:00Z"))
}

@Test func automationDailyRecomputesForTimeZoneAndCrossesYear() throws {
    let document = automationDocument([automationRule(.daily(hour: 7, minute: 0))])
    let instant = automationDate("2026-12-31T23:00:00Z")
    let losAngeles = AutomationScheduler(timeZone: TimeZone(identifier: "America/Los_Angeles")!)
    let tokyo = AutomationScheduler(timeZone: TimeZone(identifier: "Asia/Tokyo")!)
    #expect(losAngeles.nextOccurrence(document: document, after: instant)?.scheduledAt
        == automationDate("2027-01-01T15:00:00Z"))
    #expect(tokyo.nextOccurrence(document: document, after: instant)?.scheduledAt
        == automationDate("2027-01-01T22:00:00Z"))
}

@Test func automationSolarUsesLocationDayAtUTCMidnightAndKnownReference() throws {
    let calculator = SolarCalculator()
    let location = AutomationLocation(latitude: 39, longitude: -94,
        timeZoneIdentifier: "America/Chicago", label: "Reference fixture")
    // USNO reference values recorded in upstream issue #40: May 3, 2019,
    // sunrise 06:16 CDT and sunset 20:11 CDT. Independent five-minute tolerance.
    let early = calculator.events(on: automationDate("2019-05-03T06:00:00Z"), location: location)
    let late = calculator.events(on: automationDate("2019-05-04T00:20:00Z"), location: location)
    #expect(early == late)
    #expect(abs(try #require(late.sunrise).timeIntervalSince(automationDate("2019-05-03T11:16:00Z"))) < 300)
    #expect(abs(try #require(late.sunset).timeIntervalSince(automationDate("2019-05-04T01:11:00Z"))) < 300)
}

@Test func automationSolarAltitudeSchedulesTheSelectedDailyCrossing() throws {
    let location = AutomationLocation(latitude: 32.7157, longitude: -117.1611,
        timeZoneIdentifier: "America/Los_Angeles", label: "San Diego")
    let day = automationDate("2026-10-17T19:00:00Z")
    let crossing = try #require(SolarPositionCalculator().crossing(altitudeDegrees: 10,
        direction: .falling, on: day, location: location))
    let rule = automationRule(.solarAltitude(degrees: 10, direction: .falling))
    let document = automationDocument([rule], location: location)
    let scheduler = AutomationScheduler(timeZone: TimeZone(identifier: "America/Los_Angeles")!)
    let next = try #require(scheduler.nextOccurrence(document: document, after: day))
    #expect(next.scheduledAt == crossing)
    #expect(scheduler.latestDue(document: document, after: day, through: crossing)?.id == next.id)
}

@Test func automationSolarHandlesDateLineLeapDayAndNoPolarEvent() throws {
    let calculator = SolarCalculator()
    for location in [
        AutomationLocation(latitude: 1.8721, longitude: -157.4278, timeZoneIdentifier: "Pacific/Kiritimati"),
        AutomationLocation(latitude: -13.8333, longitude: -171.75, timeZoneIdentifier: "Pacific/Apia"),
        AutomationLocation(latitude: 35.6762, longitude: 139.6503, timeZoneIdentifier: "Asia/Tokyo")
    ] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(location.timeZone)
        let day = try #require(calendar.date(from: DateComponents(year: 2028, month: 2, day: 29, hour: 12)))
        let events = calculator.events(on: day, location: location)
        for event in [try #require(events.sunrise), try #require(events.sunset)] {
            #expect(calendar.isDate(event, inSameDayAs: day))
        }
    }
    let arctic = AutomationLocation(latitude: 78.2186, longitude: 15.64007, timeZoneIdentifier: "Arctic/Longyearbyen")
    let noEvents = calculator.events(on: automationDate("2026-06-21T12:00:00Z"), location: arctic)
    #expect(noEvents.sunrise == nil && noEvents.sunset == nil)
    #expect(AutomationScheduler().nextOccurrence(document: automationDocument([
        automationRule(.solarAltitude(degrees: -6, direction: .falling))]), after: automationDate("2026-10-17T00:00:00Z")) == nil)
}

@Test func automationStoreSeparatesRulesAndRuntimeAndRejectsStaleWrites() throws {
    let root = try automationTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AutomationStore(directory: root)
    #expect(try store.loadRules() == nil)
    #expect(try store.loadRuntime() == nil)
    let now = automationDate("2026-10-17T10:00:00Z")
    let document = try store.saveRules(automationDocument([automationRule(.daily(hour: 7, minute: 0))]),
                                       expectedRevision: nil, now: now)
    #expect(document.revision == 1 && document.rules[0].activatedAt == now)
    let occurrence = AutomationOccurrence(ruleID: document.rules[0].id, targetID: automationTarget,
                                         scheduledAt: now.addingTimeInterval(0.125), ruleIndex: 0)
    var runtime = AutomationRuntime(lastCheckedAt: now, observedAppearance: .light,
                                    lastSeenDocumentRevision: document.revision, pendingOccurrence: occurrence)
    runtime = try store.saveRuntime(runtime, expectedRevision: nil, now: now)
    #expect(try store.loadRuntime() == runtime)
    #expect(try store.loadRules() == document)
    #expect(throws: AutomationStoreError.revisionConflict) {
        try store.saveRules(document, expectedRevision: 0, now: now)
    }
    #expect(try store.loadRules() == document)
    runtime.record(AutomationExecutionResult(occurrence: occurrence, outcome: .uncertain, completedAt: now))
    #expect(runtime.pendingOccurrence == nil && runtime.hasProcessed(occurrence))
    _ = try store.saveRuntime(runtime, expectedRevision: runtime.revision, now: now)
}

@Test func automationStorePreservesReorderBaselinesAndResetsEditedRules() throws {
    let root = try automationTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AutomationStore(directory: root)
    let start = automationDate("2026-10-17T10:00:00Z")
    var document = try store.saveRules(automationDocument([
        automationRule(.daily(hour: 7, minute: 0)), automationRule(.appearance(.dark))]),
        expectedRevision: nil, now: start)
    document.rules.reverse()
    document = try store.saveRules(document, expectedRevision: document.revision, now: start.addingTimeInterval(60))
    #expect(document.rules.allSatisfy { $0.activatedAt == start })
    document.rules[0].targetID = automationOtherTarget
    document = try store.saveRules(document, expectedRevision: document.revision, now: start.addingTimeInterval(120))
    #expect(document.rules[0].activatedAt == start.addingTimeInterval(120))
    #expect(document.rules[1].activatedAt == start)
    document.rules[1].trigger = .daily(hour: 8, minute: 0)
    document = try store.saveRules(document, expectedRevision: document.revision, now: start.addingTimeInterval(180))
    #expect(document.rules[1].activatedAt == start.addingTimeInterval(180))
    document = try store.saveRules(document, expectedRevision: document.revision, now: start.addingTimeInterval(240))
    #expect(document.rules[1].activatedAt == start.addingTimeInterval(180))
    document.globalEnabled = false
    document = try store.saveRules(document, expectedRevision: document.revision, now: start.addingTimeInterval(300))
    document.globalEnabled = true
    document = try store.saveRules(document, expectedRevision: document.revision, now: start.addingTimeInterval(360))
    #expect(document.activatedAt == start.addingTimeInterval(360))
}

@Test func automationDeferredOccurrenceSurvivesRestartWithoutMarkingItProcessed() throws {
    let root = try automationTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AutomationStore(directory: root)
    let now = automationDate("2026-10-17T10:00:00Z")
    let occurrence = AutomationOccurrence(ruleID: UUID(), targetID: automationTarget,
                                          scheduledAt: now, ruleIndex: 0)
    let runtime = AutomationRuntime(lastCheckedAt: now, deferredOccurrence: occurrence)
    let saved = try store.saveRuntime(runtime, expectedRevision: nil, now: now)
    var restored = try #require(try store.loadRuntime())
    #expect(restored == saved)
    #expect(restored.deferredOccurrence == occurrence && !restored.hasProcessed(occurrence))
    restored.pendingOccurrence = occurrence
    restored.deferredOccurrence = nil
    #expect(restored.hasProcessed(occurrence))
    restored.record(AutomationExecutionResult(occurrence: occurrence, outcome: .uncertain, completedAt: now))
    #expect(restored.pendingOccurrence == nil && restored.deferredOccurrence == nil)
    #expect(restored.hasProcessed(occurrence))
}

@Test func automationStoreRejectsUnknownVersionsInvalidUUIDsAndSymlinks() throws {
    let root = try automationTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AutomationStore(directory: root)
    let rulesURL = root.appendingPathComponent("rules.json")
    let future = Data(#"{"version":99,"preserve":"future document"}"#.utf8)
    try future.write(to: rulesURL)
    #expect(throws: AutomationStoreError.unsupportedVersion(99)) { try store.loadRules() }
    #expect(throws: AutomationStoreError.unsupportedVersion(99)) {
        try store.saveRules(automationDocument([]), expectedRevision: nil)
    }
    #expect(try Data(contentsOf: rulesURL) == future)
    try FileManager.default.removeItem(at: rulesURL)
    let invalid = automationDocument([automationRule(.daily(hour: 7, minute: 0), target: "../../other")])
    #expect(throws: AutomationStoreError.self) { try store.saveRules(invalid, expectedRevision: nil) }
    #expect(!FileManager.default.fileExists(atPath: rulesURL.path))
    let outside = root.appendingPathComponent("untouched.json")
    try future.write(to: outside)
    try FileManager.default.createSymbolicLink(at: rulesURL, withDestinationURL: outside)
    #expect(throws: AutomationStoreError.unsafePath) { try store.loadRules() }
    #expect(throws: AutomationStoreError.unsafePath) { try store.saveRules(automationDocument([]), expectedRevision: nil) }
    #expect(try Data(contentsOf: outside) == future)
}

@Test func automationConcurrentSavesRetainOneCompleteWinner() async throws {
    let root = try automationTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AutomationStore(directory: root)
    let original = try store.saveRules(automationDocument([]), expectedRevision: nil)
    let successes = await withTaskGroup(of: Bool.self) { group in
        for minute in 0..<8 {
            group.addTask {
                var document = original
                document.rules = [automationRule(.daily(hour: 7, minute: minute))]
                do {
                    _ = try store.saveRules(document, expectedRevision: original.revision)
                    return true
                } catch { return false }
            }
        }
        var count = 0
        for await success in group where success { count += 1 }
        return count
    }
    #expect(successes == 1)
    let saved = try #require(try store.loadRules())
    #expect(saved.revision == 2 && saved.rules.count == 1)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).allSatisfy { !$0.hasSuffix(".tmp") })
}

@Test func automationStoreRejectsAncestorSymlinkBeforeCreatingAnyRedirectedDirectory() throws {
    let root = try automationTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let external = root.appendingPathComponent("external")
    try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
    let alias = root.appendingPathComponent("linked-parent")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: external)
    let redirected = AutomationStore(directory: alias.appendingPathComponent("Phonto/automation"))
    #expect(throws: AutomationStoreError.unsafePath) { try redirected.loadRules() }
    #expect(throws: AutomationStoreError.unsafePath) { try redirected.loadRuntime() }
    #expect(throws: AutomationStoreError.unsafePath) {
        try redirected.saveRules(automationDocument([]), expectedRevision: nil)
    }
    #expect(throws: AutomationStoreError.unsafePath) {
        try redirected.saveRuntime(AutomationRuntime(), expectedRevision: nil)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: external.path).isEmpty)

    // The same no-follow walk applies when a redirected state directory exists.
    let existing = external.appendingPathComponent("Phonto/automation")
    let direct = AutomationStore(directory: existing)
    let saved = try direct.saveRules(automationDocument([]), expectedRevision: nil)
    let originalBytes = try Data(contentsOf: existing.appendingPathComponent("rules.json"))
    #expect(throws: AutomationStoreError.unsafePath) { try redirected.loadRules() }
    #expect(throws: AutomationStoreError.unsafePath) {
        try redirected.saveRules(saved, expectedRevision: saved.revision)
    }
    #expect(try Data(contentsOf: existing.appendingPathComponent("rules.json")) == originalBytes)
    #expect(try direct.loadRules()?.revision == saved.revision)
}

@Test func automationRuntimeRetainsBoundedHistoryAndInvalidTriggerFailsClosed() throws {
    var runtime = AutomationRuntime()
    for index in 0..<30 {
        let occurrence = AutomationOccurrence(ruleID: UUID(), targetID: automationTarget,
            scheduledAt: automationDate("2026-10-17T00:00:00Z").addingTimeInterval(Double(index)), ruleIndex: 0)
        runtime.record(AutomationExecutionResult(occurrence: occurrence, outcome: .applied))
    }
    #expect(runtime.recentResults.count == 20)
    let invalid = automationDocument([automationRule(.daily(hour: 24, minute: 0))])
    #expect(throws: AutomationStoreError.self) { try invalid.validate() }
    #expect(AutomationScheduler().nextOccurrence(document: invalid, after: Date()) == nil)
}
