import Foundation
import Testing
@testable import PhontoCore

private let locationTarget = "11111111-0000-5000-8000-000000000001"
private let locationZone = TimeZone(identifier: "America/Los_Angeles")!
private func locationDate(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
private let locationNow = locationDate("2026-10-17T19:00:00Z")
private func locationDocument(auto: Bool = true) -> AutomationDocument {
    AutomationDocument(globalEnabled: true, activatedAt: locationDate("2026-10-01T00:00:00Z"),
        location: AutomationLocation(latitude: 32.7, longitude: -117.1,
            timeZoneIdentifier: locationZone.identifier, capturedAt: locationNow, source: .manual),
        autoUpdateLocation: auto,
        rules: [AutomationRule(trigger: .solarAltitude(degrees: -6, direction: .falling), targetID: locationTarget,
            activatedAt: locationDate("2026-10-01T00:00:00Z"))])
}
private func locationFix(latitude: Double = 32.7157, longitude: Double = -117.1611,
                         at: Date = locationNow, zone: TimeZone = locationZone) -> AutomationLocationFix {
    AutomationLocationFix(latitude: latitude, longitude: longitude, timestamp: at,
        horizontalAccuracy: 3000, systemTimeZoneID: zone.identifier)
}

@Test func successfulExplicitLocationOutranksAnOlderFailedBackgroundCache() throws {
    var document = locationDocument()
    document.location?.source = .oneTime
    let state = AutomationLocationState(status: .failed,
        fix: locationFix(at: locationNow.addingTimeInterval(-3600)),
        lastAttemptAt: locationNow.addingTimeInterval(-1800), failureMessage: "Earlier failure")
    let resolved = try #require(AutomationLocationPolicy.resolution(document: document, state: state,
        now: locationNow, timeZone: locationZone))
    #expect(resolved.location.latitude == document.location?.latitude)
    #expect(resolved.location.capturedAt == document.location?.capturedAt)
    #expect(resolved.source == .saved)
}

@Test func automationLocationPrefersSameZoneCacheOnErrorAndRestrictsFallback() throws {
    var document = locationDocument()
    let cache = locationFix(at: locationNow.addingTimeInterval(-3600))
    let failed = AutomationLocationState(status: .failed, fix: cache, failureMessage: "Fixture unavailable")
    let resolution = try #require(AutomationLocationPolicy.resolution(document: document, state: failed,
        now: locationNow, timeZone: locationZone))
    #expect(resolution.source == .cached && resolution.location.latitude == cache.latitude)
    let denied = AutomationLocationState(status: .denied)
    #expect(AutomationLocationPolicy.resolution(document: document, state: denied,
        now: locationNow, timeZone: locationZone)?.source == .fallback)
    #expect(AutomationLocationPolicy.resolution(document: document, state: AutomationLocationState(status: .requesting),
        now: locationNow, timeZone: locationZone) == nil)
    document.location?.capturedAt = nil
    #expect(AutomationLocationPolicy.resolution(document: document, state: denied,
        now: locationNow, timeZone: locationZone) == nil)
    document.location?.capturedAt = locationNow.addingTimeInterval(-86401)
    #expect(AutomationLocationPolicy.resolution(document: document, state: denied,
        now: locationNow, timeZone: locationZone) == nil)
}

@Test func automationLocationRejectsOldZoneCoordinatesAndKeepsDailyRulesAvailable() throws {
    var document = locationDocument()
    document.rules.append(AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: locationTarget,
        activatedAt: locationDate("2026-10-01T00:00:00Z")))
    let china = TimeZone(identifier: "Asia/Shanghai")!
    let state = AutomationLocationState(status: .denied, fix: locationFix())
    #expect(AutomationLocationPolicy.resolution(document: document, state: state, now: locationNow, timeZone: china) == nil)
    let scheduler = AutomationScheduler(timeZone: china)
    #expect(scheduler.nextOccurrence(document: document, after: locationNow, locationState: state)?.ruleID == document.rules[1].id)
    document.autoUpdateLocation = false
    #expect(AutomationLocationPolicy.resolution(document: document, state: state, now: locationNow, timeZone: china) == nil)
    #expect(AutomationLocationPolicy.resolution(document: document, state: state, now: locationNow, timeZone: locationZone)?.source == .saved)
}

@Test func automationLocationRequestPolicyIsHourlyCoalescedAndActiveSolarOnly() {
    var document = locationDocument()
    var state = AutomationLocationState()
    #expect(AutomationLocationPolicy.shouldRequest(document: document, state: state, now: locationNow, timeZone: locationZone))
    state.status = .requesting; state.requestedAt = locationNow; state.lastAttemptAt = locationNow
    #expect(!AutomationLocationPolicy.shouldRequest(document: document, state: state, now: locationNow.addingTimeInterval(4000), timeZone: locationZone, force: true))
    state.status = .ready; state.requestedAt = nil
    #expect(!AutomationLocationPolicy.shouldRequest(document: document, state: state, now: locationNow.addingTimeInterval(59), timeZone: locationZone, force: true))
    #expect(!AutomationLocationPolicy.shouldRequest(document: document, state: state, now: locationNow.addingTimeInterval(3599), timeZone: locationZone))
    #expect(AutomationLocationPolicy.shouldRequest(document: document, state: state, now: locationNow.addingTimeInterval(3600), timeZone: locationZone))
    let solarRule = document.rules[0]
    document.rules[0].trigger = .daily(hour: 7, minute: 0)
    #expect(!AutomationLocationPolicy.needsAutomaticLocation(document))
    document.rules[0] = solarRule; document.activePresetID = nil
    #expect(!AutomationLocationPolicy.needsAutomaticLocation(document))
    document.activePresetID = document.presets[0].id; document.globalEnabled = false
    #expect(!AutomationLocationPolicy.needsAutomaticLocation(document))
}

@Test func automationLocationRejectsStaleInaccurateFixAndRebasesOnlyMeaningfulTravel() throws {
    let document = locationDocument()
    var state = AutomationLocationPolicy.applying(.fix(locationFix()), to: AutomationLocationState(), now: locationNow, timeZone: locationZone)
    AutomationLocationPolicy.reconcileContext(document: document, state: &state, now: locationNow, timeZone: locationZone)
    #expect(state.solarContextBaseline == locationNow)
    let renewal = locationNow.addingTimeInterval(3600)
    state = AutomationLocationPolicy.applying(.fix(locationFix(latitude: 32.716, at: renewal)), to: state, now: renewal, timeZone: locationZone)
    AutomationLocationPolicy.reconcileContext(document: document, state: &state, now: renewal, timeZone: locationZone)
    #expect(state.solarContextBaseline == locationNow)
    state = AutomationLocationPolicy.applying(.fix(locationFix(latitude: 34, at: renewal)), to: state, now: renewal, timeZone: locationZone)
    AutomationLocationPolicy.reconcileContext(document: document, state: &state, now: renewal, timeZone: locationZone)
    #expect(state.solarContextBaseline == renewal)
    #expect(AutomationLocationPolicy.applying(.fix(locationFix(at: locationNow.addingTimeInterval(-301))),
        to: state, now: locationNow, timeZone: locationZone).status == .failed)
    var inaccurate = locationFix(); inaccurate.horizontalAccuracy = 10_001
    #expect(AutomationLocationPolicy.applying(.fix(inaccurate), to: state, now: locationNow, timeZone: locationZone).status == .failed)
}

@Test func automationSolarIdentitySurvivesGPSJitterAndPreventsSameDayReplay() throws {
    var document = locationDocument()
    document.rules.append(AutomationRule(trigger: document.rules[0].trigger,
        targetID: "11111111-0000-5000-8000-000000000002", activatedAt: document.rules[0].activatedAt))
    let scheduler = AutomationScheduler(timeZone: locationZone)
    let firstState = AutomationLocationState(status: .ready, fix: locationFix())
    let first = try #require(scheduler.nextOccurrence(document: document, after: locationNow, locationState: firstState))
    let shiftedState = AutomationLocationState(status: .ready, fix: locationFix(longitude: -117.1661))
    let shifted = try #require(scheduler.nextOccurrence(document: document, after: locationNow, locationState: shiftedState))
    #expect(first.solarEventID != nil && first.solarEventID == shifted.solarEventID)
    #expect(first.scheduledAt != shifted.scheduledAt)
    var runtime = AutomationRuntime()
    runtime.record(AutomationExecutionResult(occurrence: first, outcome: .applied))
    #expect(runtime.hasProcessed(shifted))
    #expect(scheduler.latestDue(document: document, after: first.scheduledAt,
        through: shifted.scheduledAt.addingTimeInterval(1), locationState: shiftedState,
        consumedSolarIDs: Set(runtime.consumedSolarIDs)) == nil)
    let next = try #require(scheduler.nextOccurrence(document: document, after: first.scheduledAt,
        locationState: shiftedState, consumedSolarIDs: Set(runtime.consumedSolarIDs)))
    #expect(next.solarEventID != first.solarEventID)
    #expect(next.ruleID == first.ruleID) // Jitter cannot promote the simultaneous lower-priority rule.
}

@Test func automationLocationRulesV2AndRuntimeV1MigrateWithoutWritesOrInventedFreshness() throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("phonto-location-migration-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
    var legacy = locationDocument(auto: false)
    legacy.rules[0].trigger = .daily(hour: 7, minute: 0)
    legacy.location?.capturedAt = nil; legacy.location?.source = nil
    var object = try #require(try JSONSerialization.jsonObject(with: encoder.encode(legacy)) as? [String: Any])
    object["version"] = 2; object.removeValue(forKey: "autoUpdateLocation")
    let rules = try JSONSerialization.data(withJSONObject: object)
    try rules.write(to: root.appendingPathComponent("rules.json"))
    let occurrence = AutomationOccurrence(ruleID: legacy.rules[0].id, targetID: locationTarget, scheduledAt: locationNow, ruleIndex: 0)
    var runtimeObject = try #require(try JSONSerialization.jsonObject(with: encoder.encode(AutomationRuntime(pendingOccurrence: occurrence))) as? [String: Any])
    runtimeObject["version"] = 1; runtimeObject.removeValue(forKey: "locationState"); runtimeObject.removeValue(forKey: "consumedSolarIDs")
    let runtimeBytes = try JSONSerialization.data(withJSONObject: runtimeObject)
    try runtimeBytes.write(to: root.appendingPathComponent("runtime.json"))
    let store = AutomationStore(directory: root)
    var migrated = try #require(try store.loadRules())
    #expect(migrated.version == AutomationDocument.currentVersion && !migrated.autoUpdateLocation && migrated.location?.capturedAt == nil)
    let runtime = try #require(try store.loadRuntime())
    #expect(runtime.version == AutomationRuntime.currentVersion && runtime.pendingOccurrence == occurrence && runtime.locationState.fix == nil)
    #expect(try Data(contentsOf: root.appendingPathComponent("rules.json")) == rules)
    #expect(try Data(contentsOf: root.appendingPathComponent("runtime.json")) == runtimeBytes)
    migrated.autoUpdateLocation = true
    migrated.rules[0].trigger = .solarAltitude(degrees: -6, direction: .falling)
    migrated = try store.saveRules(migrated, expectedRevision: migrated.revision, now: locationNow)
    #expect(migrated.rules[0].activatedAt == locationNow && migrated.activatedAt == legacy.activatedAt)
}

@Test func automationLocationWirePrecisionDoesNotResetSolarOnUnrelatedSaves() throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("phonto-location-precision-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AutomationStore(directory: root)
    var input = locationDocument(auto: false)
    input.location?.capturedAt = Date(timeIntervalSinceReferenceDate: 814_532_123.1234567)
    var saved = try store.saveRules(input, expectedRevision: nil, now: locationNow)
    #expect(try store.loadRules() == saved)
    let solarBaseline = saved.rules[0].activatedAt
    saved.presets[0].name = "Renamed only"
    saved = try store.saveRules(saved, expectedRevision: saved.revision, now: locationNow.addingTimeInterval(60))
    #expect(saved.rules[0].activatedAt == solarBaseline)
    #expect(try store.loadRules() == saved)
}

@Test func automationLocationMetadataOnlySavePreservesManualSolarBaseline() throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("phonto-location-metadata-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AutomationStore(directory: root)
    var saved = try store.saveRules(locationDocument(auto: false), expectedRevision: nil, now: locationNow)
    let originalBaseline = saved.rules[0].activatedAt
    saved.location?.capturedAt = locationNow.addingTimeInterval(30)
    saved.location?.source = .oneTime
    saved.location?.label = "Updated display label"
    saved = try store.saveRules(saved, expectedRevision: saved.revision, now: locationNow.addingTimeInterval(60))
    #expect(saved.rules[0].activatedAt == originalBaseline)
    #expect(saved.location?.capturedAt == locationNow.addingTimeInterval(30))
    #expect(saved.location?.source == .oneTime && saved.location?.label == "Updated display label")
    saved.location?.latitude = 33
    saved = try store.saveRules(saved, expectedRevision: saved.revision, now: locationNow.addingTimeInterval(120))
    #expect(saved.rules[0].activatedAt == locationNow.addingTimeInterval(120))
    saved.location?.timeZoneIdentifier = "America/Denver"
    saved = try store.saveRules(saved, expectedRevision: saved.revision, now: locationNow.addingTimeInterval(180))
    #expect(saved.rules[0].activatedAt == locationNow.addingTimeInterval(180))
    saved.autoUpdateLocation = true
    saved = try store.saveRules(saved, expectedRevision: saved.revision, now: locationNow.addingTimeInterval(240))
    #expect(saved.rules[0].activatedAt == locationNow.addingTimeInterval(240))
    saved.location?.capturedAt = locationNow.addingTimeInterval(270)
    saved = try store.saveRules(saved, expectedRevision: saved.revision, now: locationNow.addingTimeInterval(300))
    #expect(saved.rules[0].activatedAt == locationNow.addingTimeInterval(300))
    saved.location?.source = .manual
    saved = try store.saveRules(saved, expectedRevision: saved.revision, now: locationNow.addingTimeInterval(360))
    #expect(saved.rules[0].activatedAt == locationNow.addingTimeInterval(360))
    saved.location?.label = "Display metadata only"
    saved = try store.saveRules(saved, expectedRevision: saved.revision, now: locationNow.addingTimeInterval(420))
    #expect(saved.rules[0].activatedAt == locationNow.addingTimeInterval(360))
}

@Test(arguments: ["missing-runtime", "requesting", "newer-cache", "expired", "future", "other-zone"])
func explicitLocationSamplesRespectFreshnessAndStillPreferNewerAutomaticEvidence(scenario: String) throws {
    var document = locationDocument()
    document.location?.source = .oneTime
    let oldFix = locationFix(at: locationNow.addingTimeInterval(-3600))
    var state: AutomationLocationState? = .init(status: .requesting, fix: oldFix)
    switch scenario {
    case "missing-runtime": state = nil
    case "newer-cache": state?.fix = locationFix(at: locationNow.addingTimeInterval(1))
    case "expired": document.location?.capturedAt = locationNow.addingTimeInterval(-86401)
    case "future": document.location?.capturedAt = locationNow.addingTimeInterval(31)
    case "other-zone": document.location?.timeZoneIdentifier = "Asia/Shanghai"
    default: break
    }
    let resolution = try #require(AutomationLocationPolicy.resolution(document: document, state: state,
        now: locationNow, timeZone: locationZone))
    if scenario == "missing-runtime" || scenario == "requesting" {
        #expect(resolution.source == .saved && resolution.location == document.location)
    } else { #expect(resolution.source == .cached) }
}
