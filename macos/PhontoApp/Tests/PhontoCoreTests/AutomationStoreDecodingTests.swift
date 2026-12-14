import Foundation
import Testing
@testable import PhontoCore

@Test func automationStoreSingleDecodePreservesVersionAndMalformedStateErrors() throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("phonto-store-decode-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AutomationStore(directory: root)
    let file = root.appendingPathComponent("rules.json")
    let missing = AutomationStoreError.invalidDocument("Missing automation document version.")
    let invalidHeaders: [Any] = [[String: Any](), ["version": "6"], ["version": NSNull()], [1, 2, 3]]
    for object in invalidHeaders {
        let bytes = try JSONSerialization.data(withJSONObject: object)
        try bytes.write(to: file)
        #expect(throws: missing) { try store.loadRules() }
        #expect(try Data(contentsOf: file) == bytes)
    }
    try Data("{\"version\":99}".utf8).write(to: file)
    #expect(throws: AutomationStoreError.unsupportedVersion(99)) { try store.loadRules() }
    try Data("{".utf8).write(to: file)
    do { _ = try store.loadRules(); Issue.record("Malformed JSON was accepted") }
    catch { #expect((error as NSError).domain == NSCocoaErrorDomain) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["rules.json"])
}

@Test func automationStoreSingleDecodeStillValidatesRulesAndRuntime() throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("phonto-store-invariants-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AutomationStore(directory: root)
    let preset: [String: Any] = ["id": UUID().uuidString, "name": "Fixture", "rules": []]
    let invalidRules: [String: Any] = ["version": AutomationDocument.currentVersion, "revision": 0,
        "globalEnabled": false, "activatedAt": 0, "autoUpdateLocation": false,
        "presets": [preset, preset], "activePresetID": NSNull()]
    try JSONSerialization.data(withJSONObject: invalidRules).write(to: root.appendingPathComponent("rules.json"))
    #expect(throws: AutomationStoreError.self) { try store.loadRules() }
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
    var runtime = try #require(try JSONSerialization.jsonObject(with: encoder.encode(AutomationRuntime())) as? [String: Any])
    runtime["consumedSolarIDs"] = ["solar:duplicate", "solar:duplicate"]
    try JSONSerialization.data(withJSONObject: runtime).write(to: root.appendingPathComponent("runtime.json"))
    #expect(throws: AutomationStoreError.self) { try store.loadRuntime() }
    runtime["version"] = 99
    try JSONSerialization.data(withJSONObject: runtime).write(to: root.appendingPathComponent("runtime.json"))
    #expect(throws: AutomationStoreError.unsupportedVersion(99)) { try store.loadRuntime() }
}

