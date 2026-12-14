import Darwin
import Foundation
import Testing
@testable import PhontoCore

private struct StartupIdentityFixture {
    let root: URL
    let app: URL
    let resource: URL
    let identity: AutomationAppIdentity

    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("phonto-startup-proof-\(UUID())")
        app = root.appendingPathComponent("Phonto.app")
        resource = app.appendingPathComponent("Contents/Resources/nested/value.txt")
        try FileManager.default.createDirectory(at: resource.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("original".utf8).write(to: resource)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: resource.path)
        identity = AutomationAppIdentity(appPath: app.path, version: "0.18.0", build: "58",
            sourceSHA256: String(repeating: "a", count: 64), device: 1, inode: 2,
            backend: .init(device: 1, inode: 3, sha256: String(repeating: "b", count: 64)),
            agent: .init(device: 1, inode: 4, sha256: String(repeating: "c", count: 64)))
    }
    func dispose() { try? FileManager.default.removeItem(at: root) }
}

@Test @MainActor func startupIdentityFullInspectionRunsOffTheMainThread() async throws {
    let fixture = try StartupIdentityFixture(); defer { fixture.dispose() }
    let expected = fixture.identity
    let actual = try await AutomationStartupIdentity.inspectOffMain(appURL: fixture.app) { _ in
        #expect(!Thread.isMainThread)
        return expected
    }
    #expect(actual == expected)
}

@Test @MainActor func startupIdentityPollsReuseOnlyMetadataAndFinalCheckIsComplete() async throws {
    let fixture = try StartupIdentityFixture(); defer { fixture.dispose() }
    var fullChecks = 0
    let monitor = AutomationStartupIdentity(appURL: fixture.app, inspector: {
        fullChecks += 1
        await Task.yield()
        return fixture.identity
    })
    #expect(try await monitor.prepare() == fixture.identity)
    for _ in 0..<40 { try monitor.observe() }
    #expect(fullChecks == 1)
    try await monitor.verify()
    #expect(fullChecks == 2)
}

@Test @MainActor func startupIdentityEveryBundleEntryChangeInvalidatesTheAttempt() async throws {
    for mutation in ["contents", "mode", "inode", "directory", "symlink", "app"] {
        let fixture = try StartupIdentityFixture(); defer { fixture.dispose() }
        let monitor = AutomationStartupIdentity(appURL: fixture.app, inspector: { fixture.identity })
        _ = try await monitor.prepare()
        switch mutation {
        case "contents":
            let modified = try FileManager.default.attributesOfItem(atPath: fixture.resource.path)[.modificationDate]!
            try Data("modified".utf8).write(to: fixture.resource)
            // Same length and restored mtime must still invalidate ctime proof.
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: fixture.resource.path)
        case "mode":
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fixture.resource.path)
        case "inode":
            let replacement = fixture.root.appendingPathComponent("replacement")
            try Data("original".utf8).write(to: replacement)
            try FileManager.default.removeItem(at: fixture.resource)
            try FileManager.default.moveItem(at: replacement, to: fixture.resource)
        case "directory":
            try FileManager.default.createDirectory(at: fixture.app.appendingPathComponent("new-directory"), withIntermediateDirectories: false)
        case "symlink":
            try FileManager.default.createSymbolicLink(atPath: fixture.app.appendingPathComponent("linked").path,
                withDestinationPath: fixture.root.path)
        default:
            try FileManager.default.moveItem(at: fixture.app, to: fixture.root.appendingPathComponent("previous.app"))
            try FileManager.default.createDirectory(at: fixture.app, withIntermediateDirectories: false)
        }
        #expect(throws: BackendFailure.self) { try monitor.observe() }
    }
}

@Test @MainActor func startupIdentityRejectsReplacementDuringAwaitedFullInspection() async throws {
    let fixture = try StartupIdentityFixture(); defer { fixture.dispose() }
    var release: CheckedContinuation<Void, Never>?
    let monitor = AutomationStartupIdentity(appURL: fixture.app, inspector: {
        await withCheckedContinuation { release = $0 }
        return fixture.identity
    })
    let task = Task { try await monitor.prepare() }
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while release == nil, ContinuousClock.now < deadline { await Task.yield() }
    let continuation = try #require(release)
    try Data("modified".utf8).write(to: fixture.resource)
    continuation.resume()
    await #expect(throws: BackendFailure.self) { try await task.value }
}

@Test @MainActor func startupIdentityFinalContentMismatchCannotAdoptANewIdentity() async throws {
    let fixture = try StartupIdentityFixture(); defer { fixture.dispose() }
    var checks = 0
    let monitor = AutomationStartupIdentity(appURL: fixture.app, inspector: {
        checks += 1
        if checks > 1 {
            return AutomationAppIdentity(appPath: fixture.app.path, version: "changed", build: "58",
                sourceSHA256: fixture.identity.sourceSHA256, device: 1, inode: 2,
                backend: fixture.identity.backend, agent: fixture.identity.agent)
        }
        return fixture.identity
    })
    _ = try await monitor.prepare()
    await #expect(throws: BackendFailure.self) { try await monitor.verify() }
}
