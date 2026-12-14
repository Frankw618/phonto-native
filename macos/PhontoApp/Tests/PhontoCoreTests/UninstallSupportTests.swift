import Foundation
import Testing
import Darwin
@testable import PhontoCore

private struct UninstallRuntimeFixture {
    let root: URL
    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("phonto-uninstall-runtime-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    func dispose() { try? FileManager.default.removeItem(at: root) }
}

private struct UninstallFixture {
    let root: URL
    let app: URL
    init() throws {
        let fm = FileManager.default
        root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("phonto-uninstall-fixture-\(UUID().uuidString)")
        app = root.appendingPathComponent("Applications/Phonto.app")
        try fm.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: app.appendingPathComponent("Contents/MacOS/PhontoManager"))
        let info = ["CFBundleIdentifier": UninstallFiles.bundleID, "CFBundleExecutable": "PhontoManager", "CFBundlePackageType": "APPL"]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: app.appendingPathComponent("Contents/Info.plist"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--force", "--sign", "-", app.path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
    func dispose() { try? FileManager.default.removeItem(at: root) }
}

@Test func uninstallRemovesOnlyThePinnedApplicationAndPreservesSiblings() throws {
    let fixture = try UninstallFixture(); defer { fixture.dispose() }
    let sentinel = fixture.root.appendingPathComponent("Applications/Other.app")
    try Data("unrelated".utf8).write(to: sentinel)
    let snapshot = try UninstallFiles.snapshot(fixture.app)
    try UninstallFiles.removeApp(snapshot)
    #expect(!FileManager.default.fileExists(atPath: fixture.app.path))
    #expect(try Data(contentsOf: sentinel) == Data("unrelated".utf8))
}

@Test func uninstallRejectsChangedReplacedMovedAndDifferentApplications() throws {
    let fixture = try UninstallFixture(); defer { fixture.dispose() }
    let snapshot = try UninstallFiles.snapshot(fixture.app)
    let moved = fixture.root.appendingPathComponent("Applications/Moved.app")
    try FileManager.default.moveItem(at: fixture.app, to: moved)
    #expect(throws: (any Error).self) { try UninstallFiles.removeApp(snapshot) }
    try FileManager.default.copyItem(at: moved, to: fixture.app)
    #expect(throws: (any Error).self) { try UninstallFiles.removeApp(snapshot) }
    #expect(FileManager.default.fileExists(atPath: fixture.app.path))
    try Data("changed".utf8).write(to: fixture.app.appendingPathComponent("Contents/extra"))
    #expect(throws: (any Error).self) { try UninstallFiles.removeApp(snapshot) }
    let other = ["CFBundleIdentifier": "other.application", "CFBundleExecutable": "PhontoManager"]
    try PropertyListSerialization.data(fromPropertyList: other, format: .xml, options: 0).write(to: fixture.app.appendingPathComponent("Contents/Info.plist"))
    #expect(throws: BackendFailure.self) { try UninstallFiles.snapshot(fixture.app, verifySignature: false) }
}

@Test func uninstallRejectsAppAndRuntimeSymlinksWithoutTouchingTargets() throws {
    let fixture = try UninstallFixture(); defer { fixture.dispose() }
    let outside = fixture.root.appendingPathComponent("personal-video.mov")
    try Data("original".utf8).write(to: outside)
    try FileManager.default.createSymbolicLink(at: fixture.app.appendingPathComponent("Contents/linked"), withDestinationURL: outside)
    #expect(throws: BackendFailure.self) { try UninstallFiles.snapshot(fixture.app, verifySignature: false) }
    let home = fixture.root.appendingPathComponent("home")
    let cache = UninstallFiles.runtimePaths(home: home)[1]
    try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: cache, withDestinationURL: outside)
    var cleared = false
    #expect(throws: BackendFailure.self) { try UninstallFiles.removeRuntime(home: home, clearPreferences: { cleared = true }) }
    #expect(!cleared)
    #expect(try Data(contentsOf: outside) == Data("original".utf8))
}

@Test func uninstallRuntimeAllowlistNeverIncludesWallpaperStateOriginalsOrOtherDomains() throws {
    let fixture = try UninstallRuntimeFixture(); defer { fixture.dispose() }
    let fm = FileManager.default, home = fixture.root.appendingPathComponent("home")
    let targets = UninstallFiles.runtimePaths(home: home)
    let automationPreferences = home.appendingPathComponent("Library/Preferences/\(UninstallFiles.automationBundleID).plist")
    let automationCache = home.appendingPathComponent("Library/Caches/\(UninstallFiles.automationBundleID)")
    #expect(targets.contains(automationPreferences) && targets.contains(automationCache))
    #expect(Set(targets).count == targets.count)
    for target in targets {
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("phonto runtime".utf8).write(to: target)
    }
    let protected = ["Library/Preferences/.GlobalPreferences.plist", "Library/Preferences/other.app.plist",
                     "Library/Application Support/Phonto/latest", "Library/Application Support/com.apple.wallpaper/untouched",
                     "Movies/original.mov", "Library/Caches/local.frank.phonto.manager-other",
                     "Library/Preferences/\(UninstallFiles.helperBundleID).plist",
                     "Library/Preferences/\(UninstallFiles.automationBundleID)-other.plist",
                     "Library/Application Support/com.apple.TCC/unchanged"]
    for path in protected {
        let url = home.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("preserve".utf8).write(to: url)
    }
    var cleared = 0
    try UninstallFiles.removeRuntime(home: home, clearPreferences: { cleared += 1 })
    #expect(cleared == 1 && targets.allSatisfy { !fm.fileExists(atPath: $0.path) })
    for path in protected { #expect(try Data(contentsOf: home.appendingPathComponent(path)) == Data("preserve".utf8)) }
    try UninstallFiles.removeRuntime(home: home, clearPreferences: {})
}

@Test func uninstallClearsAutomationPreferencesBeforeSnapshotAndLaterServiceFlush() throws {
    let fixture = try UninstallRuntimeFixture(); defer { fixture.dispose() }
    let fm = FileManager.default, home = fixture.root.appendingPathComponent("isolated-home")
    let manager = UninstallFiles.bundleID, automation = UninstallFiles.automationBundleID
    let unrelated = "other.application"
    var cached = [manager: "manager preference", automation: "automation preference", unrelated: "preserve"]
    var sequence: [String] = []
    func preferenceURL(_ identifier: String) -> URL {
        home.appendingPathComponent("Library/Preferences/\(identifier).plist")
    }
    try fm.createDirectory(at: preferenceURL(manager).deletingLastPathComponent(), withIntermediateDirectories: true)
    for (identifier, value) in cached { try Data(value.utf8).write(to: preferenceURL(identifier)) }
    var flushError: Error?
    func flush(_ identifier: String) -> Bool {
        sequence.append("sync:\(identifier)")
        do {
            // A cleared defaults service may still publish an empty plist.
            // It must be included in the following file snapshot and removal.
            try Data((cached[identifier] ?? "empty").utf8).write(to: preferenceURL(identifier))
        } catch { flushError = error; return false }
        return true
    }
    try UninstallFiles.removeRuntime(home: home, clearPreferences: {
        try UninstallFiles.clearPreferenceDomains(helper: false, remove: {
            sequence.append("remove:\($0)")
            cached.removeValue(forKey: $0)
        }, synchronize: flush)
    })
    #expect(flushError == nil)
    #expect(sequence == ["remove:\(manager)", "sync:\(manager)", "remove:\(automation)", "sync:\(automation)"])
    #expect(cached == [unrelated: "preserve"])
    #expect(try !UninstallFiles.entryExists(preferenceURL(manager)))
    #expect(try !UninstallFiles.entryExists(preferenceURL(automation)))
    // The service no longer has either owned domain to recreate on a later flush.
    for (identifier, value) in cached { try Data(value.utf8).write(to: preferenceURL(identifier)) }
    #expect(try !UninstallFiles.entryExists(preferenceURL(automation)))
    #expect(try Data(contentsOf: preferenceURL(unrelated)) == Data("preserve".utf8))

    var temporaryDomains: [String] = []
    try UninstallFiles.clearPreferenceDomains(helper: true, remove: { temporaryDomains.append($0) }, synchronize: { temporaryDomains.append($0); return true })
    #expect(temporaryDomains == [UninstallFiles.helperBundleID, UninstallFiles.helperBundleID])
    let temporaryTargets = UninstallFiles.runtimePaths(home: home, helper: true)
    #expect(!temporaryTargets.contains(preferenceURL(manager)) && !temporaryTargets.contains(preferenceURL(automation)))
}

@Test func uninstallPreservesRuntimeFilesWhenAutomationPreferenceSyncFails() throws {
    let fixture = try UninstallRuntimeFixture(); defer { fixture.dispose() }
    let fm = FileManager.default, home = fixture.root.appendingPathComponent("isolated-home")
    let targets = UninstallFiles.runtimePaths(home: home)
    for target in targets {
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("retained for retry".utf8).write(to: target)
    }
    var removedDomains: [String] = []
    #expect(throws: BackendFailure.self) {
        try UninstallFiles.removeRuntime(home: home, clearPreferences: {
            try UninstallFiles.clearPreferenceDomains(helper: false, remove: { removedDomains.append($0) },
                synchronize: { $0 != UninstallFiles.automationBundleID })
        })
    }
    #expect(removedDomains == [UninstallFiles.bundleID, UninstallFiles.automationBundleID])
    for target in targets { #expect(try Data(contentsOf: target) == Data("retained for retry".utf8)) }
    try UninstallFiles.removeRuntime(home: home, clearPreferences: {})
    #expect(targets.allSatisfy { !fm.fileExists(atPath: $0.path) })
}

@Test func uninstallRejectsAutomationRuntimeLinksBeforeClearingAnyPreferences() throws {
    let fixture = try UninstallRuntimeFixture(); defer { fixture.dispose() }
    let fm = FileManager.default, home = fixture.root.appendingPathComponent("isolated-home")
    let cache = home.appendingPathComponent("Library/Caches/\(UninstallFiles.automationBundleID)")
    let original = fixture.root.appendingPathComponent("original.mov")
    try Data("original media".utf8).write(to: original)
    try fm.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: cache, withDestinationURL: original)
    var preferenceClears = 0
    #expect(throws: BackendFailure.self) {
        try UninstallFiles.removeRuntime(home: home, clearPreferences: { preferenceClears += 1 })
    }
    #expect(preferenceClears == 0)
    #expect(try Data(contentsOf: original) == Data("original media".utf8))
}

@Test func uninstallAutomationGuardBlocksActiveRetainedAndUnknownEvidenceBeforeMutations() throws {
    let fixture = try UninstallFixture(); defer { fixture.dispose() }
    let fm = FileManager.default, home = fixture.root.appendingPathComponent("isolated-home")
    let preferences = home.appendingPathComponent("Library/Preferences/\(UninstallFiles.automationBundleID).plist")
    try fm.createDirectory(at: preferences.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("preserve preferences".utf8).write(to: preferences)
    let app = try UninstallFiles.snapshot(fixture.app)
    let state = fixture.root.appendingPathComponent("private-location-state")
    for blocker in ["active", "retained", "unknown-process", "unknown-state"] {
        var preferenceClears = 0, finalized = false
        #expect(throws: BackendFailure.self) {
            try UninstallFiles.requireAutomationInactive(locationStateRoot: state, processIsRunning: {
                if blocker == "unknown-process" { throw BackendFailure(code: "uninstall_blocked", message: "Process inspection failed") }
                return blocker == "active"
            }, hasRetainedState: { inspected in
                #expect(inspected == state)
                if blocker == "unknown-state" { throw BackendFailure(code: "uninstall_blocked", message: "State inspection failed") }
                return blocker == "retained"
            })
            try UninstallFiles.removeRuntime(home: home, clearPreferences: { preferenceClears += 1 })
            try UninstallFiles.removeApp(app)
            finalized = true
        }
        #expect(preferenceClears == 0 && !finalized)
        #expect(try Data(contentsOf: preferences) == Data("preserve preferences".utf8))
        #expect(try UninstallFiles.snapshot(fixture.app) == app)
    }
}

@Test func uninstallAutomationGuardPreservesRetainedLeaseAndRejectsStateSymlinks() throws {
    let fixture = try UninstallRuntimeFixture(); defer { fixture.dispose() }
    let fm = FileManager.default, state = fixture.root.appendingPathComponent("private-location-state")
    try fm.createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let lock = state.appendingPathComponent("probe.lock")
    let descriptor = open(lock.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
    #expect(descriptor >= 0)
    guard descriptor >= 0 else { return }
    defer { close(descriptor) }
    #expect(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
    let before = try UninstallFiles.captureTree(state)
    #expect(throws: BackendFailure.self) {
        try UninstallFiles.requireAutomationInactive(locationStateRoot: state, processIsRunning: { false })
    }
    #expect(try UninstallFiles.captureTree(state) == before)
    let link = fixture.root.appendingPathComponent("linked-location-state")
    try fm.createSymbolicLink(at: link, withDestinationURL: state)
    #expect(throws: BackendFailure.self) {
        try UninstallFiles.requireAutomationInactive(locationStateRoot: link, processIsRunning: { false })
    }
    #expect(try UninstallFiles.captureTree(state) == before)
}

@Test func uninstallAutomationGuardRechecksBeforeLaterRemovalAndAllowsCleanRetry() throws {
    let fixture = try UninstallFixture(); defer { fixture.dispose() }
    let fm = FileManager.default, state = fixture.root.appendingPathComponent("private-location-state")
    let app = try UninstallFiles.snapshot(fixture.app)
    try UninstallFiles.requireAutomationInactive(locationStateRoot: state, processIsRunning: { false })
    try fm.createDirectory(at: state, withIntermediateDirectories: false)
    try Data("pending authorization".utf8).write(to: state.appendingPathComponent("authorization-ticket.json"))
    #expect(throws: BackendFailure.self) {
        try UninstallFiles.requireAutomationInactive(locationStateRoot: state, processIsRunning: { false })
        try UninstallFiles.removeApp(app)
    }
    #expect(try UninstallFiles.snapshot(fixture.app) == app)
    // Only the owning workflow removes its evidence. The guard itself is read-only.
    try fm.removeItem(at: state)
    try UninstallFiles.requireAutomationInactive(locationStateRoot: state, processIsRunning: { false })
    try UninstallFiles.removeApp(app)
    #expect(try !UninstallFiles.entryExists(fixture.app))
}

@Test func maintenanceProtocolRequiresReportsAndReviewTokens() throws {
    let incomplete = try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"cleanup","status":"planned"}"#.utf8))
    #expect(throws: BackendFailure.self) { try incomplete.validated(for: .cleanup, arguments: BackendArguments.maintenance(uninstall: false, dryRun: true)) }
    #expect(BackendArguments.maintenance(uninstall: true, dryRun: false, planToken: "literal token", recover: true) ==
            ["uninstall-lockscreen-wallpapers", "--recover", "--plan-token", "literal token", "--json"])
    #expect(BackendArguments.finalizeUninstall(dryRun: true) == ["finalize-uninstall-state", "--dry-run", "--json"])
}

@Test func uninstallRejectsDanglingRuntimeSymlinksBeforeClearingPreferences() throws {
    let fixture = try UninstallFixture(); defer { fixture.dispose() }
    let fm = FileManager.default
    let home = fixture.root.appendingPathComponent("isolated-home")
    let cache = UninstallFiles.runtimePaths(home: home)[1]
    let missingTarget = fixture.root.appendingPathComponent("OtherData/does-not-exist")
    try fm.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: cache, withDestinationURL: missingTarget)
    var preferenceClears = 0

    #expect(throws: BackendFailure.self) {
        try UninstallFiles.removeRuntime(home: home, clearPreferences: { preferenceClears += 1 })
    }

    #expect(preferenceClears == 0)
    #expect(try UninstallFiles.entryExists(cache))
    #expect(try fm.destinationOfSymbolicLink(atPath: cache.path) == missingTarget.path)
    #expect(try !UninstallFiles.entryExists(missingTarget))
    #expect(try UninstallFiles.entryExists(fixture.app))
}

@Test func uninstallResumesPartialAppRemovalOnlyAfterUnknownFilesArePreservedElsewhere() throws {
    let fixture = try UninstallFixture(); defer { fixture.dispose() }
    let fm = FileManager.default
    let pinned = try UninstallFiles.snapshot(fixture.app)
    // An earlier cleanup attempt already removed a known file. The remaining
    // files retain their original identities; a new file is never adopted.
    try fm.removeItem(at: fixture.app.appendingPathComponent("Contents/Info.plist"))
    let unknown = fixture.app.appendingPathComponent("Contents/new-user-document.txt")
    let document = Data("Preserve this newly added document".utf8)
    try document.write(to: unknown)
    let before = try UninstallFiles.captureTree(fixture.app)

    #expect(throws: BackendFailure.self) { try UninstallFiles.removeApp(pinned, allowMissing: true) }
    #expect(try UninstallFiles.captureTree(fixture.app) == before)

    let preserved = fixture.root.appendingPathComponent("PreservedDocument.txt")
    try fm.moveItem(at: unknown, to: preserved)
    try UninstallFiles.removeApp(pinned, allowMissing: true)
    #expect(try !UninstallFiles.entryExists(fixture.app))
    #expect(try Data(contentsOf: preserved) == document)
    // Retrying after the last known directory was removed is also safe.
    try UninstallFiles.removeApp(pinned, allowMissing: true)
    #expect(try Data(contentsOf: preserved) == document)
}

@Test func uninstallRejectsTamperedAppRootsIdentitiesAndTraversalBeforeDeletingAnything() throws {
    let fixture = try UninstallFixture(); defer { fixture.dispose() }
    let fm = FileManager.default
    let pinned = try UninstallFiles.snapshot(fixture.app)
    let other = fixture.root.appendingPathComponent("Applications/OtherData.app")
    try fm.createDirectory(at: other, withIntermediateDirectories: false)
    try Data("Unrelated application data".utf8).write(to: other.appendingPathComponent("important.txt"))
    let otherTree = try UninstallFiles.captureTree(other)
    let otherFile = try #require(otherTree.entries.first { $0.relativePath == "important.txt" })
    let traversal = UninstallFileRecord(relativePath: "../OtherData.app/important.txt", device: otherFile.device,
                                        inode: otherFile.inode, directory: false, digest: otherFile.digest)
    let traversingTree = UninstallTreeSnapshot(path: pinned.path, entries: pinned.tree.entries + [traversal])
    let invalid = [
        UninstallAppSnapshot(path: pinned.path, device: pinned.device, inode: pinned.inode,
                             digest: pinned.digest, bytes: pinned.bytes, tree: otherTree),
        UninstallAppSnapshot(path: other.path, device: pinned.device, inode: pinned.inode,
                             digest: pinned.digest, bytes: pinned.bytes, tree: otherTree),
        UninstallAppSnapshot(path: pinned.path, device: pinned.device, inode: pinned.inode &+ 1,
                             digest: pinned.digest, bytes: pinned.bytes, tree: pinned.tree),
        UninstallAppSnapshot(path: pinned.path, device: pinned.device, inode: pinned.inode,
                             digest: pinned.digest, bytes: pinned.bytes, tree: traversingTree),
    ]

    for record in invalid {
        #expect(throws: BackendFailure.self) { try UninstallFiles.removeApp(record, allowMissing: true) }
        #expect(try UninstallFiles.captureTree(fixture.app) == pinned.tree)
        #expect(try UninstallFiles.captureTree(other) == otherTree)
    }
}

@Test func uninstallRejectsLockedBundleEntriesBeforeDeletingAnyOtherEntry() throws {
    for flags in [UInt32(UF_IMMUTABLE), UInt32(UF_APPEND)] {
        let fixture = try UninstallFixture(); defer { fixture.dispose() }
        let pinned = try UninstallFiles.snapshot(fixture.app)
        let executable = fixture.app.appendingPathComponent("Contents/MacOS/PhontoManager")
        #expect(chflags(executable.path, flags) == 0)
        defer { _ = chflags(executable.path, 0) }
        #expect(throws: BackendFailure.self) { try UninstallFiles.removeApp(pinned, allowMissing: true) }
        #expect(throws: BackendFailure.self) { try UninstallFiles.snapshot(fixture.app) }
        #expect(try UninstallFiles.captureTree(fixture.app) == pinned.tree)
        #expect(chflags(executable.path, 0) == 0)
        try UninstallFiles.removeApp(pinned, allowMissing: true)
        #expect(try !UninstallFiles.entryExists(fixture.app))
    }
}
