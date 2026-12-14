import Foundation
import Testing
@testable import PhontoCore

private struct HelperLayoutFixture {
    let root: URL
    let app: URL
    let version: String

    init(version: String = "0.12.1") throws {
        self.version = version
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("phonto-helper-layout-\(UUID().uuidString)")
        app = root.appendingPathComponent("Phonto.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
        try writeInfo(["CFBundleIdentifier": UninstallFiles.bundleID, "CFBundleExecutable": "PhontoManager",
                       "CFBundleShortVersionString": version, "CFBundleVersion": "38"], to: "Contents/Info.plist")
        try JSONSerialization.data(withJSONObject: ["source_sha256": String(repeating: "a", count: 64),
            "app_version": version, "app_build": "38"]).write(to: app.appendingPathComponent("Contents/Resources/BuildManifest.json"))
        try executable(AutomationInstallation.backendPath)
        try executable(AutomationInstallation.executablePath(forVersion: version))
        if version == "0.12.1" {
            try writeInfo(["CFBundleIdentifier": AutomationInstallation.agentBundleID,
                           "CFBundleExecutable": "PhontoAutomationAgent", "CFBundlePackageType": "APPL",
                           "CFBundleShortVersionString": version, "CFBundleVersion": "38",
                           "LSUIElement": true, "NSPrincipalClass": "NSApplication",
                           "NSLocationUsageDescription": "Fixture location purpose.",
                           "NSLocationWhenInUseUsageDescription": "Fixture location purpose."],
                          to: AutomationInstallation.helperAppPath + "/Contents/Info.plist")
        }
    }

    func executable(_ relative: String) throws {
        let path = app.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("Synthetic fixture, never execute.".utf8).write(to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
    }

    func writeInfo(_ info: [String: Any], to relative: String) throws {
        let path = app.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: path)
    }

    func identity() throws -> AutomationAppIdentity {
        try AutomationInstallation.inspectAppIdentity(appURL: app, verifySignature: false)
    }

    func dispose() { try? FileManager.default.removeItem(at: root) }
}

@Test func helperApplicationIdentityPinsMetadataAndPreservesLegacyDecoding() throws {
    let nested = try HelperLayoutFixture(); defer { nested.dispose() }
    let identity = try nested.identity()
    #expect(identity.helperInfoSHA256?.count == 64)
    #expect(try AutomationInstallation.appURL(forAgentExecutable: nested.app.appendingPathComponent(AutomationInstallation.agentPath)).path == nested.app.path)
    try AutomationInstallation.validate(identity)

    let old = try HelperLayoutFixture(version: "0.12.0"); defer { old.dispose() }
    let oldIdentity = try old.identity()
    #expect(oldIdentity.helperInfoSHA256 == nil)
    var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(oldIdentity)) as? [String: Any])
    json.removeValue(forKey: "helperInfoSHA256")
    #expect(try JSONDecoder().decode(AutomationAppIdentity.self, from: JSONSerialization.data(withJSONObject: json)) == oldIdentity)
}

@Test func helperMetadataChangeInvalidatesARecordedInstallation() throws {
    let fixture = try HelperLayoutFixture(); defer { fixture.dispose() }
    let identity = try fixture.identity()
    let relative = AutomationInstallation.helperAppPath + "/Contents/Info.plist"
    var info = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: fixture.app.appendingPathComponent(relative)), format: nil) as? [String: Any])
    info["NSLocationUsageDescription"] = "Changed explanation."
    try fixture.writeInfo(info, to: relative)
    #expect(throws: BackendFailure.self) { try AutomationInstallation.validate(identity) }
    info["CFBundleIdentifier"] = UninstallFiles.bundleID
    try fixture.writeInfo(info, to: relative)
    #expect(throws: BackendFailure.self) { try fixture.identity() }
}

@Test func helperIdentityRejectsDualOrVersionMismatchedLayouts() throws {
    let fixture = try HelperLayoutFixture(); defer { fixture.dispose() }
    try fixture.executable(AutomationInstallation.legacyAgentPath)
    #expect(throws: BackendFailure.self) { try fixture.identity() }
    try FileManager.default.removeItem(at: fixture.app.appendingPathComponent(AutomationInstallation.legacyAgentPath))
    try fixture.writeInfo(["CFBundleIdentifier": UninstallFiles.bundleID, "CFBundleExecutable": "PhontoManager",
                           "CFBundleShortVersionString": "0.12.0", "CFBundleVersion": "38"], to: "Contents/Info.plist")
    #expect(throws: BackendFailure.self) { try fixture.identity() }
}

@Test func helperIdentityRejectsMissingPurposeAndSymlinkedMetadata() throws {
    let fixture = try HelperLayoutFixture(); defer { fixture.dispose() }
    let relative = AutomationInstallation.helperAppPath + "/Contents/Info.plist"
    let infoURL = fixture.app.appendingPathComponent(relative)
    let bytes = try Data(contentsOf: infoURL)
    var info = try #require(PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any])
    info.removeValue(forKey: "NSLocationUsageDescription")
    try fixture.writeInfo(info, to: relative)
    #expect(throws: BackendFailure.self) { try fixture.identity() }
    try FileManager.default.removeItem(at: infoURL)
    let external = fixture.root.appendingPathComponent("other-info.plist")
    try bytes.write(to: external)
    try FileManager.default.createSymbolicLink(at: infoURL, withDestinationURL: external)
    #expect(throws: (any Error).self) { try fixture.identity() }
}

@Test func helperParentResolutionDoesNotSearchArbitraryAncestorApps() throws {
    for path in ["/fixture/Phonto.app/Other/PhontoAutomationAgent.app/Contents/MacOS/PhontoAutomationAgent",
                 "/fixture/Phonto.app/Contents/Helpers/Other.app/Contents/MacOS/PhontoAutomationAgent",
                 "/fixture/not-an-app/Contents/Helpers/PhontoAutomationAgent.app/Contents/MacOS/PhontoAutomationAgent"] {
        #expect(throws: BackendFailure.self) { try AutomationInstallation.appURL(forAgentExecutable: URL(fileURLWithPath: path)) }
    }
}
