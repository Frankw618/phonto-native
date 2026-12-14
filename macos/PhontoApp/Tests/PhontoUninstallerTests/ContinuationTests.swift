import Foundation
import Testing
import Darwin
@testable import PhontoCore
@testable import PhontoUninstaller

private struct ContinuationFixture {
    let root: URL
    let scratch: URL
    var state: ResumeState
    init() throws {
        let fm = FileManager.default
        root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("phonto-continuation-test-\(UUID().uuidString)")
        scratch = root.appendingPathComponent("scratch")
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data("synthetic core".utf8).write(to: scratch.appendingPathComponent("phonto"))
        try fm.createDirectory(at: scratch.appendingPathComponent("Phonto Uninstaller.app/Contents/MacOS"), withIntermediateDirectories: true)
        for name in ["Info.plist", "MacOS/PhontoUninstaller"] {
            try Data("synthetic helper".utf8).write(to: scratch.appendingPathComponent("Phonto Uninstaller.app/Contents/\(name)"))
        }
        let app = root.appendingPathComponent("Applications/Phonto.app")
        try fm.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": UninstallFiles.bundleID, "CFBundleExecutable": "PhontoManager"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        let snapshot = try UninstallFiles.snapshot(app, verifySignature: false)
        state = ResumeState(ticket: UninstallTicket(parentPID: 123, parentLaunchDate: Date(timeIntervalSince1970: 1), app: snapshot, language: "en-US"),
                            scratch: try UninstallFiles.captureTree(scratch), runtime: nil)
    }
    func dispose() { try? FileManager.default.removeItem(at: root) }
    var helper: URL { scratch.appendingPathComponent("Phonto Uninstaller.app") }
    func saveRecord() throws -> URL {
        let record = scratch.appendingPathComponent("resume.json")
        try JSONEncoder().encode(state).write(to: record)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: record.path)
        return record
    }
}

@Test func finalizedContinuationSurvivesSerializationMissingCoreAndForeignScratchFile() throws {
    var fixture = try ContinuationFixture(); defer { fixture.dispose() }
    fixture.state.phase = .finalized
    fixture.state.handoffCommitted = true
    fixture.state.appRemovalStarted = true
    fixture.state.dialogText = ["done": "Completed"]
    let data = try JSONEncoder().encode(fixture.state)
    let resumed = try JSONDecoder().decode(ResumeState.self, from: data)
    #expect(resumed.phase == .finalized && resumed.appRemovalStarted && resumed.dialogText["done"] == "Completed")
    let record = fixture.scratch.appendingPathComponent("resume.json")
    try data.write(to: record)
    try FileManager.default.removeItem(at: fixture.scratch.appendingPathComponent("phonto"))
    let foreign = fixture.scratch.appendingPathComponent("personal.txt")
    try Data("preserve".utf8).write(to: foreign)
    #expect(throws: BackendFailure.self) { try PhontoUninstaller.cleanupScratch(resumed, scratch: fixture.scratch, resumeURL: record) }
    #expect(try Data(contentsOf: foreign) == Data("preserve".utf8))
    #expect(FileManager.default.fileExists(atPath: record.path))
    try FileManager.default.removeItem(at: foreign)
    try PhontoUninstaller.cleanupScratch(resumed, scratch: fixture.scratch, resumeURL: record)
    #expect(!FileManager.default.fileExists(atPath: fixture.scratch.path))
}

@Test func rejectedContinuationCannotAuthorizeCleanupOfAnotherPrivateDirectory() throws {
    let fixture = try ContinuationFixture(); defer { fixture.dispose() }
    let other = fixture.root.appendingPathComponent("OtherData")
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let valuable = other.appendingPathComponent("valuable.txt")
    try Data("other application data".utf8).write(to: valuable)
    let tampered = ResumeState(ticket: fixture.state.ticket, scratch: try UninstallFiles.captureTree(other), runtime: nil)
    #expect(throws: BackendFailure.self) {
        try PhontoUninstaller.cleanupScratch(tampered, scratch: fixture.scratch, resumeURL: fixture.scratch.appendingPathComponent("resume.json"))
    }
    #expect(try Data(contentsOf: valuable) == Data("other application data".utf8))
    #expect(FileManager.default.fileExists(atPath: fixture.scratch.appendingPathComponent("phonto").path))
}

@Test func continuationReaderRejectsLinksAndNonprivateRecordsBeforeDecoding() throws {
    let fixture = try ContinuationFixture(); defer { fixture.dispose() }
    let record = fixture.scratch.appendingPathComponent("resume.json")
    let data = try JSONEncoder().encode(fixture.state)
    try data.write(to: record)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: record.path)
    #expect(throws: BackendFailure.self) { try PhontoUninstaller.readResume(record) }
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: record.path)
    #expect(try PhontoUninstaller.readResume(record) == data)
    let link = fixture.scratch.appendingPathComponent("linked.json")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: record)
    #expect(throws: BackendFailure.self) { try PhontoUninstaller.readResume(link) }
}

@Test @MainActor func finalizedCleanupPreservesContinuationUntilBothRuntimePassesSucceed() throws {
    for failingPass in [1, 2] {
        var fixture = try ContinuationFixture(); defer { fixture.dispose() }
        fixture.state.phase = .finalized
        fixture.state.handoffCommitted = true
        let record = try fixture.saveRecord()
        let before = try UninstallFiles.captureTree(fixture.scratch)
        var clears = 0, acknowledgements = 0
        #expect(throws: BackendFailure.self) {
            try PhontoUninstaller.finishCleanup(fixture.state, scratch: fixture.scratch, resumeURL: record, clearRuntime: {
                clears += 1
                if clears == failingPass { throw BackendFailure(code: "uninstall_blocked", message: "Injected runtime cleanup failure") }
            }, presentFinish: {
                acknowledgements += 1
                #expect(FileManager.default.fileExists(atPath: fixture.helper.path))
            })
        }
        #expect(clears == failingPass && acknowledgements == failingPass - 1)
        #expect(try UninstallFiles.captureTree(fixture.scratch) == before)
        var order: [String] = []
        try PhontoUninstaller.finishCleanup(fixture.state, scratch: fixture.scratch, resumeURL: record,
            clearRuntime: { order.append("runtime") }, presentFinish: { order.append("acknowledge") })
        #expect(order == ["runtime", "acknowledge", "runtime"])
        #expect(try !UninstallFiles.entryExists(fixture.scratch))
    }
}

@Test @MainActor func finalAcknowledgementRuntimeWritesAreRemovedBeforeDeletingTheHelper() throws {
    var fixture = try ContinuationFixture(); defer { fixture.dispose() }
    fixture.state.phase = .finalized
    fixture.state.handoffCommitted = true
    let record = try fixture.saveRecord()
    let home = fixture.root.appendingPathComponent("isolated-home")
    let preferences = UninstallFiles.runtimePaths(home: home, helper: true)[0]
    try FileManager.default.createDirectory(at: preferences.deletingLastPathComponent(), withIntermediateDirectories: true)
    var clearCount = 0, acknowledgementError: Error?
    try PhontoUninstaller.finishCleanup(fixture.state, scratch: fixture.scratch, resumeURL: record, clearRuntime: {
        clearCount += 1
        #expect(FileManager.default.fileExists(atPath: fixture.helper.path))
        try UninstallFiles.removeRuntime(home: home, helper: true, clearPreferences: {})
    }, presentFinish: {
        do { try Data("synthetic final window preference".utf8).write(to: preferences) }
        catch { acknowledgementError = error }
    })
    #expect(acknowledgementError == nil && clearCount == 2)
    #expect(try !UninstallFiles.entryExists(preferences))
    #expect(try !UninstallFiles.entryExists(fixture.scratch))
}

@Test @MainActor func lockedContinuationReceiptBlocksCleanupBeforeRemovingTheHelper() throws {
    for flags in [UInt32(UF_IMMUTABLE), UInt32(UF_APPEND)] {
        var fixture = try ContinuationFixture(); defer { fixture.dispose() }
        fixture.state.phase = .finalized
        fixture.state.handoffCommitted = true
        let record = try fixture.saveRecord()
        #expect(chflags(record.path, flags) == 0)
        defer { _ = chflags(record.path, 0) }
        let before = try UninstallFiles.captureTree(fixture.scratch)
        var invoked = false
        #expect(throws: BackendFailure.self) {
            try PhontoUninstaller.finishCleanup(fixture.state, scratch: fixture.scratch, resumeURL: record,
                clearRuntime: { invoked = true }, presentFinish: { invoked = true })
        }
        #expect(!invoked)
        #expect(try UninstallFiles.captureTree(fixture.scratch) == before)
        #expect(FileManager.default.fileExists(atPath: fixture.helper.path))
        #expect(FileManager.default.fileExists(atPath: record.path))
        #expect(chflags(record.path, 0) == 0)
        try PhontoUninstaller.cleanupScratch(fixture.state, scratch: fixture.scratch, resumeURL: record)
        #expect(try !UninstallFiles.entryExists(fixture.scratch))
    }
}

@Test @MainActor func continuationLoadShowsEachFailureAndActuallyRetriesAfterRepair() async throws {
    for damagedRecord in ["permissions", "json", "signature"] {
        var fixture = try ContinuationFixture(); defer { fixture.dispose() }
        fixture.state.handoffCommitted = true
        let record = try fixture.saveRecord()
        let original = try Data(contentsOf: record)
        let before = try UninstallFiles.captureTree(fixture.helper)
        if damagedRecord == "permissions" { try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: record.path) }
        if damagedRecord == "json" { try Data("invalid JSON".utf8).write(to: record) }
        var failures = 0, signatureRepaired = false, repairError: Error?
        let result = await PhontoUninstaller.retrying(operation: {
            try PhontoUninstaller.loadContinuation(scratch: fixture.scratch, resumeURL: record, continuationApp: fixture.helper, verifyCode: { _ in
                if damagedRecord == "signature" && !signatureRepaired {
                    throw BackendFailure(code: "uninstall_blocked", message: "Injected signature verification failure")
                }
            })
        }, onFailure: { _ in
            failures += 1
            do {
                try original.write(to: record)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: record.path)
                signatureRepaired = true
                return failures == 1
            } catch { repairError = error; return false }
        })
        #expect(result != nil && failures == 1 && repairError == nil)
        #expect(try UninstallFiles.captureTree(fixture.helper) == before)
    }
}

@Test @MainActor func malformedContinuationCannotReachCleanupWhenTheUserClosesItsFailure() async throws {
    let fixture = try ContinuationFixture(); defer { fixture.dispose() }
    let duplicate = UninstallTreeSnapshot(path: fixture.scratch.path, entries: fixture.state.scratch.entries + [fixture.state.scratch.entries[0]])
    let invalid = ResumeState(ticket: fixture.state.ticket, scratch: duplicate, runtime: nil)
    let record = try fixture.saveRecord()
    try JSONEncoder().encode(invalid).write(to: record)
    let before = try UninstallFiles.captureTree(fixture.scratch)
    var failures = 0, verified = false
    let result = await PhontoUninstaller.retrying(operation: {
        try PhontoUninstaller.loadContinuation(scratch: fixture.scratch, resumeURL: record, continuationApp: fixture.helper,
                                               verifyCode: { _ in verified = true })
    }, onFailure: { _ in failures += 1; return false })
    #expect(result == nil && failures == 1 && !verified)
    #expect(try UninstallFiles.captureTree(fixture.scratch) == before)
}

@Test @MainActor func normalPreparedEOFOnlyRemovesItsScratchWithoutTouchingPreferences() async throws {
    let fixture = try ContinuationFixture(); defer { fixture.dispose() }
    let record = try fixture.saveRecord()
    let appBefore = try UninstallFiles.captureTree(URL(fileURLWithPath: fixture.state.ticket.app.path))
    var runtimeCalls = 0, failureCalls = 0
    await PhontoUninstaller.cancelPreparedHandshake(fixture.state, scratch: fixture.scratch, resumeURL: record,
        clearRuntime: { runtimeCalls += 1 }, onFailure: { _ in failureCalls += 1; return false })
    #expect(runtimeCalls == 0 && failureCalls == 0)
    #expect(try !UninstallFiles.entryExists(fixture.scratch))
    #expect(try UninstallFiles.captureTree(URL(fileURLWithPath: fixture.state.ticket.app.path)) == appBefore)
}

@Test @MainActor func failedPreparedEOFCleanupReopensOnlyForTemporaryCleanup() async throws {
    let fixture = try ContinuationFixture(); defer { fixture.dispose() }
    let record = try fixture.saveRecord()
    let app = URL(fileURLWithPath: fixture.state.ticket.app.path)
    let appBefore = try UninstallFiles.captureTree(app)
    let home = fixture.root.appendingPathComponent("isolated-home")
    let managerPreferences = UninstallFiles.runtimePaths(home: home)[0]
    let automationPreferences = home.appendingPathComponent("Library/Preferences/\(UninstallFiles.automationBundleID).plist")
    let helperPreferences = UninstallFiles.runtimePaths(home: home, helper: true)[0]
    let wallpaperState = home.appendingPathComponent("Library/Application Support/Phonto/maintenance.json")
    for url in [managerPreferences, automationPreferences, helperPreferences, wallpaperState] {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("preserve existing state".utf8).write(to: url)
    }
    #expect(chflags(record.path, UInt32(UF_IMMUTABLE)) == 0)
    defer { _ = chflags(record.path, 0) }
    var failures = 0, runtimeCalls = 0
    await PhontoUninstaller.cancelPreparedHandshake(fixture.state, scratch: fixture.scratch, resumeURL: record,
        clearRuntime: { runtimeCalls += 1 }, onFailure: { _ in failures += 1; return false })
    #expect(failures == 1 && runtimeCalls == 0)
    #expect(FileManager.default.fileExists(atPath: fixture.helper.path))
    #expect(chflags(record.path, 0) == 0)
    // Cancellation may already have removed the copied core. Temporary-only
    // recovery must not require or execute that binary to finish its own cleanup.
    try FileManager.default.removeItem(at: fixture.scratch.appendingPathComponent("phonto"))
    var verifiedCore = false
    let resumed = try PhontoUninstaller.loadContinuation(scratch: fixture.scratch, resumeURL: record, continuationApp: fixture.helper,
                                                         verifyCode: { _ in verifiedCore = true })
    #expect(!resumed.handoffCommitted && !verifiedCore)
    var coreOrManagerCalls = 0, acknowledgements = 0, cleanupError: Error?
    await PhontoUninstaller.routeContinuation(resumed, uninstall: { _ in coreOrManagerCalls += 1 }, temporaryCleanup: { state in
        do {
            try PhontoUninstaller.finishTemporaryCleanup(state, scratch: fixture.scratch, resumeURL: record, clearRuntime: {
                runtimeCalls += 1
                try UninstallFiles.removeRuntime(home: home, helper: true, clearPreferences: {})
            }, presentFinish: { acknowledgements += 1 })
        } catch { cleanupError = error }
    })
    #expect(cleanupError == nil && coreOrManagerCalls == 0 && runtimeCalls == 2 && acknowledgements == 1)
    #expect(try !UninstallFiles.entryExists(fixture.scratch))
    #expect(try !UninstallFiles.entryExists(helperPreferences))
    #expect(try UninstallFiles.captureTree(app) == appBefore)
    for url in [managerPreferences, automationPreferences, wallpaperState] { #expect(try Data(contentsOf: url) == Data("preserve existing state".utf8)) }
}

@Test @MainActor func missingHandoffAuthorizationNeverUsesHistoricalPhaseAsApproval() async throws {
    for phase in [FinalizationPhase.prepared, .finalizing, .finalized] {
        var fixture = try ContinuationFixture(); defer { fixture.dispose() }
        fixture.state.phase = phase
        fixture.state.appRemovalStarted = true
        fixture.state.handoffCommitted = true
        let record = try fixture.saveRecord()
        var historical = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [String: Any])
        historical.removeValue(forKey: "handoffCommitted")
        try JSONSerialization.data(withJSONObject: historical).write(to: record)
        let resumed = try PhontoUninstaller.loadContinuation(scratch: fixture.scratch, resumeURL: record, continuationApp: fixture.helper,
                                                             verifyCode: { _ in Issue.record("An uncommitted record must not execute a core verification") })
        #expect(!resumed.handoffCommitted && resumed.phase == phase)
        var uninstallCalls = 0, temporaryCalls = 0
        await PhontoUninstaller.routeContinuation(resumed, uninstall: { _ in uninstallCalls += 1 }, temporaryCleanup: { _ in temporaryCalls += 1 })
        #expect(uninstallCalls == 0 && temporaryCalls == 1)
        #expect(throws: BackendFailure.self) {
            try PhontoUninstaller.finishCleanup(resumed, scratch: fixture.scratch, resumeURL: record,
                clearRuntime: { Issue.record("Unconfirmed manager cleanup was reached") }, presentFinish: {})
        }
    }
}

@Test @MainActor func commitMustBeSavedSuccessfullyBeforeRoutingToUninstallAndSurvivesReload() async throws {
    let fixture = try ContinuationFixture(); defer { fixture.dispose() }
    let record = try fixture.saveRecord()
    let app = URL(fileURLWithPath: fixture.state.ticket.app.path)
    let appBefore = try UninstallFiles.captureTree(app)
    #expect(chflags(record.path, UInt32(UF_IMMUTABLE)) == 0)
    defer { _ = chflags(record.path, 0) }
    var attempts = 0, failures = 0, persistedWasFalse = false
    let committed = await PhontoUninstaller.retrying(operation: {
        attempts += 1
        return try PhontoUninstaller.commitHandoff(fixture.state, at: record)
    }, onFailure: { _ in
        failures += 1
        persistedWasFalse = (try? JSONDecoder().decode(ResumeState.self, from: PhontoUninstaller.readResume(record)).handoffCommitted) == false
        return chflags(record.path, 0) == 0 && failures == 1
    })
    #expect(attempts == 2 && failures == 1 && persistedWasFalse && !fixture.state.handoffCommitted)
    #expect(committed?.handoffCommitted == true)
    let reopened = try PhontoUninstaller.loadContinuation(scratch: fixture.scratch, resumeURL: record, continuationApp: fixture.helper, verifyCode: { _ in })
    #expect(reopened.handoffCommitted)
    var uninstallCalls = 0, temporaryCalls = 0
    await PhontoUninstaller.routeContinuation(reopened, uninstall: { _ in uninstallCalls += 1 }, temporaryCleanup: { _ in temporaryCalls += 1 })
    #expect(uninstallCalls == 1 && temporaryCalls == 0)
    #expect(try UninstallFiles.captureTree(app) == appBefore)
}
