import Foundation
import Testing
import PhontoCore
@testable import PhontoManager

private struct StatusIdentityFixture {
    let root: URL
    let app: URL

    init(legacy: Bool = false, parentDirectory: URL = FileManager.default.temporaryDirectory) throws {
        root = parentDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("phonto-status-cache-\(UUID().uuidString)")
        app = root.appendingPathComponent("Phonto.app")
        let paths = ["Contents/Info.plist", "Contents/Resources/BuildManifest.json", AutomationInstallation.backendPath]
            + (legacy ? [AutomationInstallation.legacyAgentPath]
               : [AutomationInstallation.agentPath, AutomationInstallation.helperAppPath + "/Contents/Info.plist"])
        for path in paths { try write(path, content: "Synthetic status fixture. Never execute.") }
    }

    func write(_ relative: String, content: String) throws {
        let url = app.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
    }

    func dispose() { try? FileManager.default.removeItem(at: root) }
}

private func statusFixtureIdentity(_ app: URL) throws -> AutomationAppIdentity {
    let executable = try JSONDecoder().decode(AutomationExecutableIdentity.self, from: Data(
        #"{"device":1,"inode":2,"sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}"#.utf8))
    return AutomationAppIdentity(appPath: app.path, version: "0.12.4", build: "43",
        sourceSHA256: String(repeating: "b", count: 64), device: 1, inode: 3,
        backend: executable, agent: executable)
}

@Test @MainActor func automationStatusIdentityCacheHashesOnceForStablePolls() throws {
    let fixture = try StatusIdentityFixture(); defer { fixture.dispose() }
    var inspections = 0
    let cache = AutomationStatusIdentityCache { app in
        inspections += 1
        return try statusFixtureIdentity(app)
    }
    let initial = try cache.identity(for: fixture.app)
    for _ in 0..<10 { #expect(try cache.identity(for: fixture.app) == initial) }
    // Unrelated activity beside the app must not cause multi-megabyte rehashes.
    try Data("Unrelated sibling".utf8).write(to: fixture.root.appendingPathComponent("unrelated.txt"))
    #expect(try cache.identity(for: fixture.app) == initial)
    #expect(inspections == 1)
}

@Test(arguments: [false, true]) @MainActor
func automationStatusIdentityCacheAcceptsOnlyKnownSystemAliasSpellings(underTemporaryRoot: Bool) throws {
    let parent = underTemporaryRoot ? URL(fileURLWithPath: "/private/tmp") : FileManager.default.temporaryDirectory
    let fixture = try StatusIdentityFixture(parentDirectory: parent); defer { fixture.dispose() }
    let path = fixture.app.path
    let aliasPath = path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path
    #expect(aliasPath.hasPrefix(underTemporaryRoot ? "/tmp/" : "/var/"))
    let privatePath = "/private" + aliasPath
    var inspections = 0
    let cache = AutomationStatusIdentityCache { app in
        inspections += 1
        return try statusFixtureIdentity(app)
    }
    let throughAlias = try cache.identity(for: URL(fileURLWithPath: aliasPath))
    let throughDirectory = try cache.identity(for: URL(fileURLWithPath: privatePath))
    #expect(throughAlias == throughDirectory && inspections == 1)
}

@Test(arguments: ["Contents/Info.plist", "Contents/Resources/BuildManifest.json",
                  AutomationInstallation.backendPath, AutomationInstallation.agentPath,
                  AutomationInstallation.helperAppPath + "/Contents/Info.plist"])
@MainActor func automationStatusIdentityCacheRechecksEveryIdentityBearingFile(relative: String) throws {
    let fixture = try StatusIdentityFixture(); defer { fixture.dispose() }
    var inspections = 0
    let cache = AutomationStatusIdentityCache { app in
        inspections += 1
        return try statusFixtureIdentity(app)
    }
    _ = try cache.identity(for: fixture.app)
    let file = try FileHandle(forWritingTo: fixture.app.appendingPathComponent(relative))
    try file.seekToEnd(); try file.write(contentsOf: Data(" Changed.".utf8)); try file.close()
    _ = try cache.identity(for: fixture.app)
    _ = try cache.identity(for: fixture.app)
    #expect(inspections == 2)
}

@Test @MainActor func automationStatusIdentityCacheDetectsSameSizeReplacementAndNewAppInode() throws {
    let fixture = try StatusIdentityFixture(); defer { fixture.dispose() }
    var inspections = 0
    let cache = AutomationStatusIdentityCache { app in
        inspections += 1
        return try statusFixtureIdentity(app)
    }
    _ = try cache.identity(for: fixture.app)
    let backend = fixture.app.appendingPathComponent(AutomationInstallation.backendPath)
    let bytes = try Data(contentsOf: backend)
    let modified = try #require(FileManager.default.attributesOfItem(atPath: backend.path)[.modificationDate] as? Date)
    try bytes.write(to: backend, options: .atomic)
    try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: backend.path)
    _ = try cache.identity(for: fixture.app)
    #expect(inspections == 2)
    let replacement = fixture.root.appendingPathComponent("replacement.app")
    try FileManager.default.copyItem(at: fixture.app, to: replacement)
    try FileManager.default.moveItem(at: fixture.app, to: fixture.root.appendingPathComponent("retired.app"))
    try FileManager.default.moveItem(at: replacement, to: fixture.app)
    _ = try cache.identity(for: fixture.app)
    #expect(inspections == 3)
}

@Test(arguments: [false, true]) @MainActor
func automationStatusIdentityCacheNoticesPreviouslyAbsentHelperLayouts(legacy: Bool) throws {
    let fixture = try StatusIdentityFixture(legacy: legacy); defer { fixture.dispose() }
    var inspections = 0
    let cache = AutomationStatusIdentityCache { app in
        inspections += 1
        return try statusFixtureIdentity(app)
    }
    _ = try cache.identity(for: fixture.app)
    try fixture.write(legacy ? AutomationInstallation.agentPath : AutomationInstallation.legacyAgentPath,
        content: "A conflicting synthetic helper layout.")
    _ = try cache.identity(for: fixture.app)
    // The full production inspector then owns rejection of ambiguous layouts.
    #expect(inspections == 2)
}

@Test @MainActor func automationStatusIdentityCacheKeysTheApplicationPath() throws {
    let first = try StatusIdentityFixture(), second = try StatusIdentityFixture()
    defer { first.dispose(); second.dispose() }
    var inspections = 0
    let cache = AutomationStatusIdentityCache { app in
        inspections += 1
        return try statusFixtureIdentity(app)
    }
    let firstIdentity = try cache.identity(for: first.app)
    let secondIdentity = try cache.identity(for: second.app)
    #expect(firstIdentity.appPath != secondIdentity.appPath && inspections == 2)
    #expect(try cache.identity(for: second.app) == secondIdentity)
    #expect(inspections == 2)
}

@Test @MainActor func automationStatusIdentityCacheDoesNotRetainInspectionOrFilesystemFailures() throws {
    let fixture = try StatusIdentityFixture(); defer { fixture.dispose() }
    var inspections = 0, fail = true
    let cache = AutomationStatusIdentityCache { app in
        inspections += 1
        if fail { throw BackendFailure(code: "automation_blocked", message: "Synthetic inspection failure") }
        return try statusFixtureIdentity(app)
    }
    #expect(throws: BackendFailure.self) { try cache.identity(for: fixture.app) }
    fail = false
    _ = try cache.identity(for: fixture.app)
    #expect(inspections == 2)
    let backend = fixture.app.appendingPathComponent(AutomationInstallation.backendPath)
    try FileManager.default.removeItem(at: backend)
    #expect(throws: BackendFailure.self) { try cache.identity(for: fixture.app) }
    try fixture.write(AutomationInstallation.backendPath, content: "Restored synthetic backend.")
    _ = try cache.identity(for: fixture.app)
    #expect(inspections == 3)
    cache.invalidate()
    _ = try cache.identity(for: fixture.app)
    #expect(inspections == 4)
}

@Test @MainActor func automationStatusIdentityCacheRejectsReplacementDuringInspection() throws {
    let fixture = try StatusIdentityFixture(); defer { fixture.dispose() }
    var inspections = 0
    let cache = AutomationStatusIdentityCache { app in
        inspections += 1
        if inspections == 1 { try fixture.write(AutomationInstallation.backendPath, content: "Concurrent replacement.") }
        return try statusFixtureIdentity(app)
    }
    #expect(throws: BackendFailure.self) { try cache.identity(for: fixture.app) }
    _ = try cache.identity(for: fixture.app)
    _ = try cache.identity(for: fixture.app)
    #expect(inspections == 2)
}

@Test(arguments: ["Contents/Info.plist", "Contents/Resources"])
@MainActor func automationStatusIdentityCacheRejectsSymlinkedFilesAndBundleAncestors(relative: String) throws {
    let fixture = try StatusIdentityFixture(); defer { fixture.dispose() }
    var inspections = 0
    let cache = AutomationStatusIdentityCache { app in
        inspections += 1
        return try statusFixtureIdentity(app)
    }
    _ = try cache.identity(for: fixture.app)
    let original = fixture.app.appendingPathComponent(relative)
    let moved = fixture.root.appendingPathComponent("moved-entry")
    try FileManager.default.moveItem(at: original, to: moved)
    try FileManager.default.createSymbolicLink(at: original, withDestinationURL: moved)
    #expect(throws: BackendFailure.self) { try cache.identity(for: fixture.app) }
    #expect(inspections == 1)
    try FileManager.default.removeItem(at: original)
    try FileManager.default.moveItem(at: moved, to: original)
    _ = try cache.identity(for: fixture.app)
    #expect(inspections == 2)
}

@Test @MainActor func automationStatusIdentityCacheRejectsSymlinkedExternalAncestor() throws {
    let fixture = try StatusIdentityFixture(); defer { fixture.dispose() }
    let alias = fixture.root.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.app.deletingLastPathComponent())
    var inspections = 0
    let cache = AutomationStatusIdentityCache { app in
        inspections += 1
        return try statusFixtureIdentity(app)
    }
    #expect(throws: BackendFailure.self) { try cache.identity(for: alias.appendingPathComponent("Phonto.app")) }
    #expect(inspections == 0)
}
