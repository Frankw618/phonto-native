import Foundation
import Testing
@testable import PhontoCore

private let presetTarget = "11111111-0000-5000-8000-000000000001"
private let presetOtherTarget = "11111111-0000-5000-8000-000000000002"
private func presetDate(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
private let presetBaseline = presetDate("2026-10-17T06:00:00Z")
private func presetRule(_ trigger: AutomationTrigger = .daily(hour: 7, minute: 0),
                        target: String = presetTarget) -> AutomationRule {
    AutomationRule(trigger: trigger, targetID: target, activatedAt: presetBaseline)
}
private func presetDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("phonto-presets-test-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}
private struct LegacyAutomationDocumentV1: Encodable {
    let version = 1
    let revision: UInt64
    let globalEnabled: Bool
    let activatedAt: Date
    let location: AutomationLocation?
    let rules: [AutomationRule]
}

private func legacyRuleDocumentBytes(_ document: AutomationDocument, version: Int) throws -> Data {
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
    var object = try #require(try JSONSerialization.jsonObject(with: encoder.encode(document)) as? [String: Any])
    var presets = try #require(object["presets"] as? [[String: Any]])
    for index in presets.indices {
        var rules = try #require(presets[index]["rules"] as? [[String: Any]])
        for rule in rules.indices { rules[rule]["enabled"] = false }
        presets[index]["rules"] = rules
    }
    object["version"] = version
    if version == 1 {
        object["rules"] = presets[0]["rules"]
        object.removeValue(forKey: "presets"); object.removeValue(forKey: "activePresetID")
    } else { object["presets"] = presets }
    if version < 3 { object.removeValue(forKey: "autoUpdateLocation") }
    if version < 4 { object.removeValue(forKey: "alignmentRequest") }
    return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
}

@Test(arguments: [1, 2, 3, 4, 5])
func automationRuleSchemaV6PreservesClockAndAppearanceRulesWithoutWritingOrCreatingIntent(version: Int) throws {
    let root = try presetDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let rules = [presetRule(), presetRule(.appearance(.dark), target: presetOtherTarget),
                 presetRule(.daily(hour: 12, minute: 0), target: presetOtherTarget)]
    let original = AutomationDocument(revision: 41, globalEnabled: true, activatedAt: presetBaseline,
        autoUpdateLocation: true, rules: rules)
    let bytes = try legacyRuleDocumentBytes(original, version: version)
    let file = root.appendingPathComponent("rules.json")
    try bytes.write(to: file)
    let modified = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
    let store = AutomationStore(directory: root)
    let migrated = try #require(try store.loadRules())
    #expect(migrated.version == AutomationDocument.currentVersion && migrated.revision == 41 && migrated.globalEnabled)
    #expect(migrated.rules == rules && migrated.alignmentRequest == nil)
    #expect(migrated.autoUpdateLocation == (version >= 3))
    #expect(try Data(contentsOf: file) == bytes)
    #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date == modified)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["rules.json"])

    let scheduler = AutomationScheduler(timeZone: TimeZone(secondsFromGMT: 0)!)
    let now = presetDate("2026-10-17T08:00:00Z")
    #expect(scheduler.latestDue(document: migrated, after: presetBaseline, through: now)?.ruleID == rules[0].id)
    #expect(scheduler.currentTarget(document: migrated, at: now, appearance: .light)?.ruleID == rules[0].id)
    #expect(scheduler.nextOccurrence(document: migrated, after: presetBaseline.addingTimeInterval(1800))?.ruleID == rules[0].id)
    #expect(!AutomationLocationPolicy.needsAutomaticLocation(migrated))
    var appearanceOnly = migrated; appearanceOnly.rules = [rules[1]]
    #expect(scheduler.currentTarget(document: appearanceOnly, at: now, appearance: .dark)?.ruleID == rules[1].id)
    var switchedOff = migrated; switchedOff.globalEnabled = false
    #expect(scheduler.currentTarget(document: switchedOff, at: now, appearance: .dark) == nil)
    #expect(scheduler.nextOccurrence(document: switchedOff, after: now) == nil)
    #expect(!AutomationLocationPolicy.needsAutomaticLocation(switchedOff))

    let saved = try store.saveRules(migrated, expectedRevision: 41, now: now)
    let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    let presets = try #require(object["presets"] as? [[String: Any]])
    let encodedRules = try #require(presets[0]["rules"] as? [[String: Any]])
    #expect(object["version"] as? Int == AutomationDocument.currentVersion && object["globalEnabled"] as? Bool == true)
    #expect(encodedRules.count == rules.count && encodedRules.allSatisfy { $0["enabled"] == nil })
    #expect(saved.rules == rules && saved.activatedAt == presetBaseline && saved.alignmentRequest == nil)
}

@Test func automationRuleSchemaV6KeepsAnExistingV4AlignmentRequest() throws {
    let root = try presetDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    var original = AutomationDocument(globalEnabled: true, activatedAt: presetBaseline, rules: [presetRule()])
    original.requestAlignment(at: presetBaseline)
    let bytes = try legacyRuleDocumentBytes(original, version: 4)
    let file = root.appendingPathComponent("rules.json")
    try bytes.write(to: file)
    let store = AutomationStore(directory: root)
    let migrated = try #require(try store.loadRules())
    #expect(migrated.version == AutomationDocument.currentVersion && migrated.alignmentRequest == original.alignmentRequest)
    #expect(try Data(contentsOf: file) == bytes)
    let saved = try store.saveRules(migrated, expectedRevision: migrated.revision,
        now: presetBaseline.addingTimeInterval(7200))
    #expect(saved.alignmentRequest == original.alignmentRequest && saved.rules == original.rules)
}

@Test(arguments: [false, true])
func automationPresetV1MigrationOnlyReadsAndExplicitSaveWritesCurrentVersion(emptyRules: Bool) throws {
    let root = try presetDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let location: AutomationLocation? = emptyRules ? nil :
        AutomationLocation(latitude: 32, longitude: -117, timeZoneIdentifier: "America/Los_Angeles")
    let rules = emptyRules ? [] : [presetRule(), presetRule(.appearance(.dark), target: presetOtherTarget)]
    let revision: UInt64 = emptyRules ? 0 : 41
    let activatedAt = emptyRules ? Date(timeIntervalSince1970: 0) : presetBaseline
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
    let original = try encoder.encode(LegacyAutomationDocumentV1(revision: revision, globalEnabled: !emptyRules,
        activatedAt: activatedAt, location: location, rules: rules))
    let path = root.appendingPathComponent("rules.json")
    try original.write(to: path)
    let beforeAttributes = try FileManager.default.attributesOfItem(atPath: path.path)
    let store = AutomationStore(directory: root)
    var migrated = try #require(try store.loadRules())
    #expect(migrated.version == AutomationDocument.currentVersion && migrated.revision == revision)
    #expect(migrated.globalEnabled == !emptyRules && migrated.presets.count == 1)
    #expect(migrated.activePresetID == AutomationDocument.defaultPresetID)
    #expect(migrated.activePreset?.name == "Default" && migrated.rules == rules)
    #expect(migrated.activatedAt == activatedAt && migrated.location == location)
    #expect(try store.loadRules() == migrated)
    #expect(try Data(contentsOf: path) == original)
    #expect(try FileManager.default.attributesOfItem(atPath: path.path)[.modificationDate] as? Date
        == beforeAttributes[.modificationDate] as? Date)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["rules.json"])
    migrated.presets[0].name = "Morning"
    let saved = try store.saveRules(migrated, expectedRevision: revision, now: presetBaseline.addingTimeInterval(7200))
    let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
    #expect(json["version"] as? Int == AutomationDocument.currentVersion && json["rules"] == nil)
    #expect((json["presets"] as? [[String: Any]])?.first?["name"] as? String == "Morning")
    #expect(saved.revision == revision + 1 && saved.rules == rules && saved.activatedAt == activatedAt)
    #expect(throws: AutomationStoreError.revisionConflict) {
        try store.saveRules(migrated, expectedRevision: revision)
    }
}

@Test func automationPresetSwitchEstablishesFutureBaselineWithoutSelectingFallback() throws {
    let root = try presetDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let store = AutomationStore(directory: root)
    let first = AutomationPreset(name: "Day", rules: [presetRule()])
    let second = AutomationPreset(name: "Evening", rules: [presetRule(target: presetOtherTarget)])
    var document = try store.saveRules(AutomationDocument(globalEnabled: true, activatedAt: presetBaseline,
        presets: [first, second], activePresetID: first.id), expectedRevision: nil, now: presetBaseline)
    let switchTime = presetDate("2026-10-17T08:00:00Z")
    document.activePresetID = second.id
    document = try store.saveRules(document, expectedRevision: document.revision, now: switchTime)
    #expect(document.activatedAt == switchTime && document.rules[0].id == second.rules[0].id)
    let scheduler = AutomationScheduler(timeZone: TimeZone(secondsFromGMT: 0)!)
    #expect(scheduler.latestDue(document: document, after: presetBaseline, through: switchTime.addingTimeInterval(60)) == nil)
    #expect(scheduler.nextOccurrence(document: document, after: switchTime)?.scheduledAt
        == presetDate("2026-10-18T07:00:00Z"))
    document.presets.removeAll { $0.id == second.id }; document.activePresetID = nil
    document = try store.saveRules(document, expectedRevision: document.revision, now: switchTime.addingTimeInterval(60))
    #expect(document.globalEnabled && document.activePresetID == nil && document.rules.isEmpty)
    #expect(scheduler.nextOccurrence(document: document, after: switchTime) == nil)
    #expect(document.presets.count == 1)
    document.rules = [presetRule()]
    #expect(document.activePresetID == nil && document.presets[0].rules == first.rules)
}

@Test func automationPresetInactiveEditsAndCreationPreserveActiveScheduling() throws {
    let root = try presetDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let store = AutomationStore(directory: root)
    let first = AutomationPreset(name: "Day", rules: [presetRule()])
    let second = AutomationPreset(name: "Evening", rules: [presetRule(target: presetOtherTarget)])
    var document = try store.saveRules(AutomationDocument(globalEnabled: true, activatedAt: presetBaseline,
        presets: [first, second], activePresetID: first.id), expectedRevision: nil, now: presetBaseline)
    let originalRules = document.rules
    let editingTime = presetDate("2026-10-17T06:30:00Z")
    document.presets[1].name = "Weekend"
    document.presets[1].rules[0].trigger = .daily(hour: 9, minute: 0)
    let added = AutomationPreset(name: " Holiday ", rules: [presetRule(.daily(hour: 10, minute: 0), target: presetOtherTarget)])
    document.presets.append(added)
    document = try store.saveRules(document, expectedRevision: document.revision, now: editingTime)
    #expect(document.activePresetID == first.id && document.activatedAt == presetBaseline)
    #expect(document.rules == originalRules && document.presets[1].rules[0].activatedAt == editingTime)
    #expect(added.name == "Holiday" && added.id != first.id && added.rules[0].id != first.rules[0].id)
    #expect(document.presets[2].rules[0].activatedAt == editingTime)
    let scheduler = AutomationScheduler(timeZone: TimeZone(secondsFromGMT: 0)!)
    #expect(scheduler.latestDue(document: document, after: presetBaseline,
        through: presetDate("2026-10-17T10:00:00Z"))?.targetID == presetTarget)
}

@Test func automationPresetValidationRejectsInvalidNamesIdentitiesActiveAndLimits() throws {
    let preset = AutomationPreset(name: "Valid", rules: [presetRule()])
    var document = AutomationDocument(presets: [preset], activePresetID: preset.id)
    document.presets.append(preset)
    #expect(throws: AutomationStoreError.self) { try document.validate() }
    document.presets = [preset, AutomationPreset(name: "Copy", rules: preset.rules)]
    #expect(throws: AutomationStoreError.self) { try document.validate() }
    document.presets = [preset]; document.activePresetID = UUID()
    #expect(throws: AutomationStoreError.self) { try document.validate() }
    document.activePresetID = preset.id
    for name in ["", "  untrimmed", String(repeating: "a", count: 81)] {
        document.presets[0].name = name
        #expect(throws: AutomationStoreError.self) { try document.validate() }
    }
    document.presets = (0..<33).map { AutomationPreset(name: "Preset \($0)") }
    document.activePresetID = nil
    #expect(throws: AutomationStoreError.self) { try document.validate() }
    document.presets = [AutomationPreset(name: "Too many", rules: (0..<129).map { _ in presetRule() })]
    #expect(throws: AutomationStoreError.self) { try document.validate() }
    document.presets = []; document.globalEnabled = true
    try document.validate()
    #expect(AutomationScheduler().nextOccurrence(document: document, after: Date()) == nil)
}

@Test func automationPresetMaximumLegalDocumentRoundTripsWithinBoundedStorage() throws {
    let root = try presetDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let presets = (0..<32).map { index in
        AutomationPreset(name: "Preset \(index)", rules: (0..<128).map { _ in presetRule() })
    }
    let store = AutomationStore(directory: root)
    let document = try store.saveRules(AutomationDocument(presets: presets, activePresetID: presets[0].id),
        expectedRevision: nil, now: presetBaseline)
    #expect(try store.loadRules() == document)
}
