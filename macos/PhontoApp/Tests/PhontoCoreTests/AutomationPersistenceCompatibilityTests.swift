import Foundation
import Testing
@testable import PhontoCore

private func automationProtocolFixture(_ name: String) throws -> Data {
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { root.deleteLastPathComponent() }
    return try Data(contentsOf: root.appendingPathComponent("tests/fixtures/protocol/automation/\(name)"))
}

@Test func automationVersionsMatchSharedInstallerAndUninstallMatrix() throws {
    let matrix = try #require(try JSONSerialization.jsonObject(
        with: automationProtocolFixture("compatibility-matrix.json")) as? [String: Any])
    #expect(matrix["format_version"] as? Int == 1)
    let currentVersions = ["rules": AutomationDocument.currentVersion,
        "runtime": AutomationRuntime.currentVersion, "manual-request": AutomationManualRequest.currentVersion]
    let records = try #require(matrix["records"] as? [[String: Any]])
    #expect(Set(records.compactMap { $0["kind"] as? String }) == Set(currentVersions.keys))
    for record in records {
        let kind = try #require(record["kind"] as? String)
        let currentVersion = try #require(record["current_version"] as? Int)
        #expect(currentVersions[kind] == currentVersion)
        let accepted = try #require(record["accepted_versions"] as? [Int])
        let rejected = try #require(record["rejected_versions"] as? [Int])
        #expect(accepted == Array(1...currentVersion) && rejected == [0, currentVersion + 1])
        for version in accepted + rejected {
            var object = try #require(record["template"] as? [String: Any])
            object["version"] = version
            let bytes = try JSONSerialization.data(withJSONObject: object)
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
            func decodeVersion() throws -> Int {
                switch kind {
                case "rules": return try decoder.decode(AutomationDocument.self, from: bytes).version
                case "runtime": return try decoder.decode(AutomationRuntime.self, from: bytes).version
                default: return try decoder.decode(AutomationManualRequest.self, from: bytes).version
                }
            }
            if accepted.contains(version) {
                #expect(try decodeVersion() == currentVersion, "\(kind) v\(version)")
            } else if kind == "manual-request" {
                #expect(throws: DecodingError.self) { try decodeVersion() }
            } else {
                #expect(throws: AutomationStoreError.unsupportedVersion(version)) { try decodeVersion() }
            }
        }
    }
}

@Test func automationRuntimeV4SharedFixtureRetainsResourcePause() throws {
    let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
    let runtime = try decoder.decode(AutomationRuntime.self,
        from: automationProtocolFixture("runtime-v4-resource-paused.json"))
    #expect(runtime.version == 4 && runtime.revision == 7)
    #expect(runtime.resourceRecovery?.phase == .paused)
    #expect(runtime.resourceRecovery?.targetID == "22222222-3333-4444-8555-666666666666")
    #expect(runtime.resourceRecovery?.message?.isEmpty == false)
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
    #expect(try decoder.decode(AutomationRuntime.self, from: encoder.encode(runtime)) == runtime)
}

@Test func automationRulesV5SharedFixtureRoundTripsWithoutPerRuleFlags() throws {
    let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
    let document = try decoder.decode(AutomationDocument.self, from: automationProtocolFixture("rules-v5.json"))
    try document.validate()
    #expect(document.version == AutomationDocument.currentVersion && document.revision == 2 && !document.globalEnabled)
    #expect(document.activePreset?.name == "Synthetic Morning")
    #expect(document.rules.count == 1 && document.rules[0].trigger == .daily(hour: 7, minute: 30))
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
    let bytes = try encoder.encode(document)
    #expect(try decoder.decode(AutomationDocument.self, from: bytes) == document)
    let object = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    let presets = try #require(object["presets"] as? [[String: Any]])
    let rules = try #require(presets[0]["rules"] as? [[String: Any]])
    #expect(rules.allSatisfy { $0["enabled"] == nil })
}

@Test func automationManualV2SharedFixturePreservesItsPurpose() throws {
    let bytes = try automationProtocolFixture("manual-request-v2.json")
    let request = try JSONDecoder().decode(AutomationManualRequest.self, from: bytes)
    #expect(request.version == 2 && request.purpose == .libraryMutation)
    #expect(request.ownerPID == 123456)
    #expect(request.requestedAt.timeIntervalSinceReferenceDate == 813888000)
    #expect(try JSONDecoder().decode(AutomationManualRequest.self, from: JSONEncoder().encode(request)) == request)
}

@Test func automationManualV1DefaultsToAuthorizationWithoutRewritingTheRequest() throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("phonto-manual-schema-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var object = try #require(try JSONSerialization.jsonObject(with: automationProtocolFixture("manual-request-v2.json")) as? [String: Any])
    object["version"] = 1; object.removeValue(forKey: "purpose")
    let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    let file = root.appendingPathComponent("manual-request.json")
    try bytes.write(to: file)
    let modified = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
    let request = try #require(try AutomationControl(rootURL: root).manualRequest())
    #expect(request.version == 2 && request.purpose == .locationAuthorization)
    #expect(try Data(contentsOf: file) == bytes)
    #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date == modified)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["manual-request.json"])
    let encoded = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
    #expect(encoded["version"] as? Int == 2 && encoded["purpose"] as? String == "locationAuthorization")
}

@Test func automationManualV2RejectsMissingAndUnknownPurpose() throws {
    let valid = try #require(try JSONSerialization.jsonObject(with: automationProtocolFixture("manual-request-v2.json")) as? [String: Any])
    for mode in ["missing", "unknown"] {
        var object = valid
        switch mode {
        case "missing": object.removeValue(forKey: "purpose")
        default: object["purpose"] = "unknownPurpose"
        }
        let bytes = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(AutomationManualRequest.self, from: bytes) }
    }
}
