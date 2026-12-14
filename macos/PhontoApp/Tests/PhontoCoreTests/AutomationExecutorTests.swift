import Darwin
import Foundation
import Testing
@testable import PhontoCore

private let executorTarget = "11111111-0000-5000-8000-000000000001"
private let executorOther = "11111111-0000-5000-8000-000000000002"
private func executorDate(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }

private actor ExecutorBackend: WallpaperBackend {
    var calls: [(String, [String])] = []
    var failures: [String: [BackendFailure]] = [:]
    var holdCommand: String?
    var gate: CheckedContinuation<Void, Never>?
    var activationStatus = "activated"
    var omittedTargets: Set<String> = []

    func hold(_ command: String) { holdCommand = command }
    func failNext(_ command: String, code: String) {
        failures[command, default: []].append(BackendFailure(code: code, message: "Fixture \(code)"))
    }
    func release() { gate?.resume(); gate = nil }
    func useUnchangedResult() { activationStatus = "unchanged" }
    func omitTarget(_ id: String) { omittedTargets.insert(id) }
    func count(_ command: String) -> Int { calls.filter { $0.0 == command }.count }
    func targets() -> [String] { calls.filter { $0.0 == "activate" }.map { $0.1[1] } }
    func waitFor(_ command: String, count expected: Int = 1) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while count(command) < expected || (holdCommand == command && gate == nil) {
            guard ContinuousClock.now < deadline else { throw AutomationStoreError.io("Fixture backend did not reach its gate.") }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
    func performRequest(_ arguments: [String], expectedCommand: String,
             progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        calls.append((expectedCommand, arguments))
        if holdCommand == expectedCommand {
            await withCheckedContinuation { gate = $0 }
            holdCommand = nil
        }
        if var queue = failures[expectedCommand], !queue.isEmpty {
            let failure = queue.removeFirst(); failures[expectedCommand] = queue
            throw failure
        }
        if expectedCommand == "list" {
            let items = [executorTarget, executorOther].filter { !omittedTargets.contains($0) }.map { id in
                #"{"id":"\#(id)","name":"Synthetic wallpaper","resource_state":"ready","selection":"not_selected","can_delete":true,"video_path":"/fixture/video.mov","thumbnail_path":"/fixture/thumbnail.png","ownership_changed":false}"#
            }.joined(separator: ",")
            return try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"list","backend_state":"ready","catalog_compatibility":{"state":"compatible","local_version":2,"system_version":2,"can_upgrade":false},"capabilities":{"activation_v1":true},"items":[\#(items)]}"#.utf8))
        }
        return try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"activate","status":"\#(activationStatus)","asset_id":"\#(arguments[1])","scope":"all_displays_and_spaces","slots":["desktop","screen_saver"],"changed_nodes":\#(activationStatus == "unchanged" ? 0 : 2)}"#.utf8))
    }
}

@MainActor private final class ExecutorFixture {
    let root: URL
    let store: AutomationStore
    let control: AutomationControl
    let backend = ExecutorBackend()
    let identity: AutomationAppIdentity
    var instant = executorDate("2026-10-17T07:01:00Z")
    var theme: AutomationAppearance = .light
    var identityValid = true
    var identityChecks = 0
    var noWriterProof = true
    var noWriterChecks = 0
    var onNoWriterProof: (() throws -> Void)?
    var systemTimeZone = TimeZone(secondsFromGMT: 0)!

    init(rules: [AutomationRule]? = nil, enabled: Bool = true, baseline: Bool = true) throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("phonto-executor-test-\(UUID())")
        store = AutomationStore(directory: root)
        control = AutomationControl(rootURL: root)
        let executable = AutomationExecutableIdentity(device: 1, inode: 1, sha256: String(repeating: "a", count: 64))
        identity = AutomationAppIdentity(appPath: "/synthetic/Phonto.app", version: "test", build: "1",
            sourceSHA256: String(repeating: "b", count: 64), device: 1, inode: 1, backend: executable, agent: executable)
        let active = executorDate("2026-10-17T06:00:00Z")
        let rules = rules ?? [AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: executorTarget, activatedAt: active)]
        _ = try store.saveRules(AutomationDocument(globalEnabled: enabled, activatedAt: active, rules: rules),
                               expectedRevision: nil, now: active)
        if baseline {
            _ = try store.saveRuntime(AutomationRuntime(lastCheckedAt: executorDate("2026-10-17T06:59:00Z"),
                observedAppearance: .light), expectedRevision: nil, now: active)
        }
    }
    func coordinator() throws -> AutomationExecutionCoordinator {
        try AutomationExecutionCoordinator(storage: store, control: control,
            session: control.publishSession(identity: identity), backend: backend,
            validateInstallation: { [self] in
                identityChecks += 1
                if !identityValid { throw AutomationStoreError.io("Installed app changed in fixture.") }
            }, confirmNoWriters: { [self] in
                noWriterChecks += 1
                try onNoWriterProof?()
                if !noWriterProof { throw AutomationStoreError.io("An old writer is still active in fixture.") }
            }, now: { [self] in instant }, appearance: { [self] in theme },
            timeZone: { [self] in systemTimeZone })
    }
    func dispose() { try? FileManager.default.removeItem(at: root) }
}

@Test @MainActor func automationExecutorStopDrainsWriterAndAcknowledgesOnlyOnce() async throws {
    let fixture = try ExecutorFixture(); defer { fixture.dispose() }
    await fixture.backend.hold("activate")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start)
    try await fixture.backend.waitFor("activate")
    let request = try fixture.control.requestStop()
    // Deliberately omit file notification: drain must still recheck the barrier.
    #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("control-stopped.json").path))
    await fixture.backend.release()
    await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.recentResults.last?.outcome == .applied)
    #expect(try fixture.control.hasAcknowledgment(for: request, installation: fixture.identity))
    let acknowledgment = try Data(contentsOf: fixture.root.appendingPathComponent("control-stopped.json"))
    let revision = coordinator.checkpoint.revision
    for _ in 0..<3 { coordinator.notify(.configuration); await coordinator.waitUntilIdle() }
    #expect(coordinator.checkpoint.revision == revision)
    #expect(try Data(contentsOf: fixture.root.appendingPathComponent("control-stopped.json")) == acknowledgment)
    #expect(await fixture.backend.count("activate") == 1)
}

@MainActor private func requestFixtureAlignment(_ fixture: ExecutorFixture) throws -> AutomationDocument {
    var document = try #require(try fixture.store.loadRules())
    document.requestAlignment(at: fixture.instant)
    return try fixture.store.saveRules(document, expectedRevision: document.revision, now: fixture.instant)
}

@Test @MainActor func automationAlignmentExecutesOnceAndRestartDoesNotOverrideManualChoice() async throws {
    let fixture = try ExecutorFixture(); defer { fixture.dispose() }
    fixture.instant = executorDate("2026-10-17T07:30:00Z")
    let document = try requestFixtureAlignment(fixture)
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.targets() == [executorTarget])
    #expect(coordinator.checkpoint.alignment?.requestID == document.alignmentRequest?.id)
    #expect(coordinator.checkpoint.alignment?.phase == .applied)
    coordinator.notify(.configuration); coordinator.notify(.timer); await coordinator.waitUntilIdle()
    let restarted = try fixture.coordinator()
    restarted.notify(.start); await restarted.waitUntilIdle()
    #expect(await fixture.backend.targets() == [executorTarget])
    #expect(restarted.checkpoint.alignment?.phase == .applied)
}

@Test @MainActor func automationAlignmentBusyWaitResolvesTheNewCurrentTarget() async throws {
    let fixture = try ExecutorFixture(rules: [
        AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: executorTarget),
        AutomationRule(trigger: .daily(hour: 8, minute: 0), targetID: executorOther)])
    defer { fixture.dispose() }
    _ = try requestFixtureAlignment(fixture)
    await fixture.backend.failNext("list", code: "busy")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.count("activate") == 0)
    #expect(coordinator.checkpoint.alignment?.waitingReason == .busy)
    #expect(coordinator.nextCheckInterval() <= 5)
    fixture.instant = executorDate("2026-10-17T08:01:00Z")
    coordinator.notify(.timer); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.targets() == [executorOther])
}

@Test @MainActor func automationAlignmentSupersedesPresetDuringAwaitedRead() async throws {
    let fixture = try ExecutorFixture(); defer { fixture.dispose() }
    var document = try requestFixtureAlignment(fixture)
    let alternate = AutomationPreset(name: "Alternate", rules: [
        AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: executorOther)])
    document.presets.append(alternate)
    document = try fixture.store.saveRules(document, expectedRevision: document.revision, now: fixture.instant)
    await fixture.backend.hold("list")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); try await fixture.backend.waitFor("list")
    document.activePresetID = alternate.id
    document.requestAlignment(at: fixture.instant)
    document = try fixture.store.saveRules(document, expectedRevision: document.revision, now: fixture.instant)
    await fixture.backend.release(); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.targets() == [executorOther])
    #expect(coordinator.checkpoint.alignment?.requestID == document.alignmentRequest?.id)
}

@Test @MainActor func automationAlignmentUnchangedIntentRechecksEditedRuleBeforeFailure() async throws {
    for listFails in [false, true] {
        let fixture = try ExecutorFixture(); defer { fixture.dispose() }
        var document = try requestFixtureAlignment(fixture)
        let requestID = document.alignmentRequest?.id
        if listFails { await fixture.backend.failNext("list", code: "invalid_state") }
        else { await fixture.backend.omitTarget(executorTarget) }
        await fixture.backend.hold("list")
        let coordinator = try fixture.coordinator()
        coordinator.notify(.start); try await fixture.backend.waitFor("list")
        document.rules[0].targetID = executorOther
        document = try fixture.store.saveRules(document, expectedRevision: document.revision, now: fixture.instant)
        #expect(document.alignmentRequest?.id == requestID)
        await fixture.backend.release(); await coordinator.waitUntilIdle()
        #expect(await fixture.backend.targets() == [executorOther])
        #expect(coordinator.checkpoint.alignment?.phase == .applied)
    }
}

@Test @MainActor func automationAlignmentRechecksTimeAndAppearanceAfterListing() async throws {
    for appearanceOnly in [false, true] {
        let rules = appearanceOnly ? [
            AutomationRule(trigger: .appearance(.light), targetID: executorTarget),
            AutomationRule(trigger: .appearance(.dark), targetID: executorOther)] : [
            AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: executorTarget),
            AutomationRule(trigger: .daily(hour: 8, minute: 0), targetID: executorOther)]
        let fixture = try ExecutorFixture(rules: rules); defer { fixture.dispose() }
        _ = try requestFixtureAlignment(fixture)
        await fixture.backend.hold("list")
        let coordinator = try fixture.coordinator()
        coordinator.notify(.start); try await fixture.backend.waitFor("list")
        fixture.instant = executorDate("2026-10-17T08:01:00Z"); fixture.theme = .dark
        await fixture.backend.release(); await coordinator.waitUntilIdle()
        #expect(await fixture.backend.targets() == [executorOther])
    }
}

@Test @MainActor func automationAlignmentStartedWriteDrainsBeforeNewestPreset() async throws {
    let fixture = try ExecutorFixture(); defer { fixture.dispose() }
    var document = try requestFixtureAlignment(fixture)
    let alternate = AutomationPreset(name: "Alternate", rules: [
        AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: executorOther)])
    document.presets.append(alternate)
    document = try fixture.store.saveRules(document, expectedRevision: document.revision, now: fixture.instant)
    await fixture.backend.hold("activate")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); try await fixture.backend.waitFor("activate")
    document.activePresetID = alternate.id; document.requestAlignment(at: fixture.instant)
    document = try fixture.store.saveRules(document, expectedRevision: document.revision, now: fixture.instant)
    coordinator.notify(.configuration)
    #expect(await fixture.backend.targets() == [executorTarget])
    await fixture.backend.release(); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.targets() == [executorTarget, executorOther])
    #expect(coordinator.checkpoint.alignment?.requestID == document.alignmentRequest?.id)
}

@Test @MainActor func automationAlignmentTerminalFailureRequiresFreshExplicitRetry() async throws {
    for code in ["invalid_target", "protocol_error"] {
        let fixture = try ExecutorFixture(); defer { fixture.dispose() }
        _ = try requestFixtureAlignment(fixture)
        await fixture.backend.failNext("activate", code: code)
        let coordinator = try fixture.coordinator()
        coordinator.notify(.start); await coordinator.waitUntilIdle()
        #expect(coordinator.checkpoint.alignment?.phase == (code == "protocol_error" ? .uncertain : .failed))
        coordinator.notify(.timer); await coordinator.waitUntilIdle()
        #expect(await fixture.backend.count("activate") == 1)
        _ = try requestFixtureAlignment(fixture)
        coordinator.notify(.configuration); await coordinator.waitUntilIdle()
        #expect(await fixture.backend.count("activate") == 2)
        #expect(coordinator.checkpoint.alignment?.phase == .applied)
    }
}

@Test @MainActor func automationAlignmentMissingWinnerFailsWithoutSubstitutingOlderRule() async throws {
    let fixture = try ExecutorFixture(rules: [
        AutomationRule(trigger: .daily(hour: 6, minute: 0), targetID: executorTarget),
        AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: executorOther)])
    defer { fixture.dispose() }
    _ = try requestFixtureAlignment(fixture)
    await fixture.backend.omitTarget(executorOther)
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.count("activate") == 0)
    #expect(coordinator.checkpoint.alignment?.targetID == executorOther)
    #expect(coordinator.checkpoint.alignment?.phase == .failed)
}

@Test @MainActor func automationAlignmentUnchangedCompletesAndInterruptedWriterDoesNotReplay() async throws {
    let unchanged = try ExecutorFixture(); defer { unchanged.dispose() }
    _ = try requestFixtureAlignment(unchanged)
    await unchanged.backend.useUnchangedResult()
    let coordinator = try unchanged.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.alignment?.phase == .unchanged)

    let interrupted = try ExecutorFixture(); defer { interrupted.dispose() }
    let document = try requestFixtureAlignment(interrupted)
    let request = try #require(document.alignmentRequest)
    let rule = try #require(document.rules.first)
    let occurrence = AutomationOccurrence(ruleID: rule.id, targetID: rule.targetID,
        scheduledAt: interrupted.instant, ruleIndex: 0, alignmentRequestID: request.id)
    var runtime = try #require(try interrupted.store.loadRuntime())
    runtime.pendingOccurrence = occurrence
    runtime.alignment = AutomationAlignmentState(request: request, phase: .applying,
        ruleID: rule.id, targetID: rule.targetID, updatedAt: interrupted.instant)
    _ = try interrupted.store.saveRuntime(runtime, expectedRevision: runtime.revision, now: interrupted.instant)
    let restarted = try interrupted.coordinator()
    restarted.notify(.start); await restarted.waitUntilIdle()
    #expect(await interrupted.backend.count("activate") == 0)
    #expect(restarted.checkpoint.alignment?.phase == .uncertain)
}

@Test @MainActor func automationAlignmentWaitsForConditionAndDisableSupersedesIt() async throws {
    let fixture = try ExecutorFixture(rules: [
        AutomationRule(trigger: .appearance(.dark), targetID: executorTarget)])
    defer { fixture.dispose() }
    var document = try requestFixtureAlignment(fixture)
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.alignment?.waitingReason == .condition)
    document.globalEnabled = false
    document = try fixture.store.saveRules(document, expectedRevision: document.revision, now: fixture.instant)
    fixture.theme = .dark
    coordinator.notify(.configuration); coordinator.notify(.appearance)
    await coordinator.waitUntilIdle()
    #expect(await fixture.backend.count("activate") == 0)
    #expect(document.alignmentRequest == nil)
}

@Test @MainActor func automationAlignmentIdleWaitDoesNotRewriteRuntimeEachHeartbeat() async throws {
    let triggers: [AutomationTrigger] = [.appearance(.dark), .solarAltitude(degrees: -6, direction: .rising)]
    for trigger in triggers {
        let fixture = try ExecutorFixture(rules: [AutomationRule(trigger: trigger, targetID: executorTarget)])
        defer { fixture.dispose() }
        _ = try requestFixtureAlignment(fixture)
        let coordinator = try fixture.coordinator()
        coordinator.notify(.start); await coordinator.waitUntilIdle()
        let saved = try #require(try fixture.store.loadRuntime())
        let bytes = try Data(contentsOf: fixture.root.appendingPathComponent("runtime.json"))
        #expect(saved.alignment?.phase == .waiting)
        for _ in 0..<5 {
            fixture.instant.addTimeInterval(60)
            coordinator.notify(.timer); await coordinator.waitUntilIdle()
        }
        #expect(coordinator.checkpoint.revision == saved.revision)
        #expect(coordinator.checkpoint.alignment?.updatedAt == saved.alignment?.updatedAt)
        #expect(try Data(contentsOf: fixture.root.appendingPathComponent("runtime.json")) == bytes)
        #expect(await fixture.backend.count("activate") == 0)
        if case .appearance = trigger {
            fixture.theme = .dark
            coordinator.notify(.appearance); await coordinator.waitUntilIdle()
            #expect(await fixture.backend.targets() == [executorTarget])
            #expect(coordinator.checkpoint.alignment?.phase == .applied)
        }
    }
}

@Test @MainActor func automationExecutorCompletedProcessingDoesNotRetainCoordinator() async throws {
    let fixture = try ExecutorFixture(); defer { fixture.dispose() }
    weak var observed: AutomationExecutionCoordinator?
    do {
        let coordinator = try fixture.coordinator()
        observed = coordinator
        coordinator.notify(.start)
        await coordinator.waitUntilIdle()
        #expect(await fixture.backend.count("activate") == 1)
    }
    #expect(observed == nil)
}

@Test @MainActor func automationAlignmentLocationArrivalCompletesOnlyAnUnfulfilledRequest() async throws {
    for hasDailyFallback in [false, true] {
        var rules = [AutomationRule(trigger: .solarAltitude(degrees: -6, direction: .rising), targetID: executorOther)]
        if hasDailyFallback {
            rules.append(AutomationRule(trigger: .daily(hour: 5, minute: 0), targetID: executorTarget))
        }
        let fixture = try ExecutorFixture(rules: rules); defer { fixture.dispose() }
        var document = try #require(try fixture.store.loadRules())
        document.autoUpdateLocation = true; document.requestAlignment(at: fixture.instant)
        _ = try fixture.store.saveRules(document, expectedRevision: document.revision, now: fixture.instant)
        let coordinator = try fixture.coordinator()
        coordinator.locationRequestHandler = { _ in }
        coordinator.notify(.start); await coordinator.waitUntilIdle()
        #expect(await fixture.backend.targets() == (hasDailyFallback ? [executorTarget] : []))
        if !hasDailyFallback { #expect(coordinator.checkpoint.alignment?.waitingReason == .location) }
        coordinator.updateLocation(.fix(AutomationLocationFix(latitude: 0, longitude: 0, timestamp: fixture.instant,
            horizontalAccuracy: 100, systemTimeZoneID: fixture.systemTimeZone.identifier)))
        await coordinator.waitUntilIdle()
        #expect(await fixture.backend.targets() == [hasDailyFallback ? executorTarget : executorOther])
        #expect(coordinator.checkpoint.alignment?.phase == .applied)
    }
}

@Test @MainActor func automationAlignmentNewLocationDuringReadReplacesTheFallbackBeforeWriting() async throws {
    let fixture = try ExecutorFixture(rules: [
        AutomationRule(trigger: .daily(hour: 5, minute: 0), targetID: executorTarget),
        AutomationRule(trigger: .solarAltitude(degrees: -6, direction: .rising), targetID: executorOther)])
    defer { fixture.dispose() }
    var document = try #require(try fixture.store.loadRules())
    document.autoUpdateLocation = true; document.requestAlignment(at: fixture.instant)
    _ = try fixture.store.saveRules(document, expectedRevision: document.revision, now: fixture.instant)
    await fixture.backend.hold("list")
    let coordinator = try fixture.coordinator()
    coordinator.locationRequestHandler = { _ in }
    coordinator.notify(.start); try await fixture.backend.waitFor("list")
    coordinator.updateLocation(.fix(AutomationLocationFix(latitude: 0, longitude: 0, timestamp: fixture.instant,
        horizontalAccuracy: 100, systemTimeZoneID: fixture.systemTimeZone.identifier)))
    await fixture.backend.release(); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.targets() == [executorOther])
}

@Test @MainActor func automationAlignmentStopDuringReadNeverStartsItsWriter() async throws {
    let fixture = try ExecutorFixture(); defer { fixture.dispose() }
    _ = try requestFixtureAlignment(fixture)
    await fixture.backend.hold("list")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); try await fixture.backend.waitFor("list")
    let stop = try fixture.control.requestStop()
    await fixture.backend.release(); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.count("activate") == 0)
    #expect(try fixture.control.hasAcknowledgment(for: stop, installation: fixture.identity))
}

@Test @MainActor func automationExecutorIdleHeartbeatDetectsStopWithoutFileWatcher() async throws {
    let fixture = try ExecutorFixture(); defer { fixture.dispose() }
    fixture.instant = executorDate("2026-10-17T06:59:00Z")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(coordinator.nextCheckInterval() == 60)
    let request = try fixture.control.requestStop()
    coordinator.notify(.timer); await coordinator.waitUntilIdle()
    #expect(try fixture.control.hasAcknowledgment(for: request, installation: fixture.identity))
    #expect(await fixture.backend.count("list") == 0)
}

@Test @MainActor func automationExecutorDisabledOrAbsentSettingsExitWithoutManagerUnregister() async throws {
    for absent in [false, true] {
        let fixture = try ExecutorFixture(enabled: false); defer { fixture.dispose() }
        if absent { try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("rules.json")) }
        let coordinator = try fixture.coordinator()
        var exits = 0
        coordinator.requestExit = {
            exits += 1
            #expect(!coordinator.isProcessing && coordinator.checkpoint.pendingOccurrence == nil)
        }
        coordinator.notify(.start); await coordinator.waitUntilIdle()
        #expect(exits == 1 && coordinator.exitRequested)
        #expect(await fixture.backend.count("list") == 0)
        #expect(try fixture.control.stopRequest() == nil)
        coordinator.notify(.timer); coordinator.notify(.configuration)
        await coordinator.waitUntilIdle()
        #expect(exits == 1)
        coordinator.requestExit = nil
    }
}

@Test @MainActor func automationExecutorDisableWaitsForStartedWriterBeforeExit() async throws {
    let fixture = try ExecutorFixture(); defer { fixture.dispose() }
    await fixture.backend.hold("activate")
    let coordinator = try fixture.coordinator()
    var exits = 0
    coordinator.requestExit = {
        exits += 1
        #expect(!coordinator.isProcessing && coordinator.checkpoint.pendingOccurrence == nil)
        #expect(coordinator.checkpoint.recentResults.last?.outcome == .applied)
    }
    coordinator.notify(.start); try await fixture.backend.waitFor("activate")
    var document = try #require(try fixture.store.loadRules())
    document.globalEnabled = false
    _ = try fixture.store.saveRules(document, expectedRevision: document.revision, now: fixture.instant)
    coordinator.notify(.configuration)
    #expect(exits == 0 && coordinator.isProcessing)
    await fixture.backend.release(); await coordinator.waitUntilIdle()
    #expect(exits == 1 && coordinator.exitRequested)
    coordinator.requestExit = nil
}

@Test @MainActor func automationExecutorStopAcknowledgmentIsDurableBeforeNormalExit() async throws {
    let fixture = try ExecutorFixture(); defer { fixture.dispose() }
    let stop = try fixture.control.requestStop()
    let coordinator = try fixture.coordinator()
    var exits = 0
    coordinator.requestExit = {
        exits += 1
        #expect(!coordinator.isProcessing)
        #expect((try? fixture.control.hasAcknowledgment(for: stop, installation: fixture.identity)) == true)
    }
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(exits == 1 && coordinator.exitRequested)
    #expect(await fixture.backend.count("activate") == 0)
    coordinator.requestExit = nil
}

@Test @MainActor func automationExecutorBlockedExitDoesNotRewriteFailureOnItsOwnNotification() async throws {
    let fixture = try ExecutorFixture(enabled: false); defer { fixture.dispose() }
    fixture.noWriterProof = false
    let coordinator = try fixture.coordinator()
    var exits = 0
    coordinator.requestExit = { exits += 1 }
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(exits == 0 && !coordinator.exitRequested)
    #expect(coordinator.checkpoint.failureMessage?.contains("old writer") == true)
    let saved = try Data(contentsOf: fixture.root.appendingPathComponent("runtime.json"))
    coordinator.notify(.configuration); await coordinator.waitUntilIdle()
    #expect(try Data(contentsOf: fixture.root.appendingPathComponent("runtime.json")) == saved)
    fixture.noWriterProof = true
    coordinator.notify(.timer); await coordinator.waitUntilIdle()
    #expect(exits == 1 && coordinator.checkpoint.failureMessage == nil)
}

@Test @MainActor func automationExecutorNewEnableRevokesDisabledExitBeforeCallback() async throws {
    let fixture = try ExecutorFixture(enabled: false); defer { fixture.dispose() }
    let coordinator = try fixture.coordinator()
    var exits = 0
    var restored = false
    coordinator.requestExit = { exits += 1 }
    coordinator.reschedule = { _ in
        guard !restored else { return }
        restored = true
        do {
            var document = try #require(try fixture.store.loadRules())
            document.globalEnabled = true
            _ = try fixture.store.saveRules(document, expectedRevision: document.revision, now: fixture.instant)
        } catch { Issue.record(error) }
    }
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(restored && exits == 0 && !coordinator.exitRequested)
    #expect(coordinator.document?.globalEnabled == true)
}

@Test @MainActor func automationExecutorEnableDuringWriterProofRevokesDisabledExit() async throws {
    let fixture = try ExecutorFixture(enabled: false); defer { fixture.dispose() }
    var restored = false
    fixture.onNoWriterProof = { [unowned fixture] in
        guard !restored else { return }
        restored = true
        var document = try #require(try fixture.store.loadRules())
        document.globalEnabled = true
        _ = try fixture.store.saveRules(document, expectedRevision: document.revision, now: fixture.instant)
    }
    let coordinator = try fixture.coordinator()
    var exits = 0
    coordinator.requestExit = { exits += 1 }
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(restored && exits == 0 && !coordinator.exitRequested)
    #expect(coordinator.document?.globalEnabled == true)
}

@Test @MainActor func automationExecutorEnabledRulesRemainAliveWithoutManager() async throws {
    let fixture = try ExecutorFixture(); defer { fixture.dispose() }
    let coordinator = try fixture.coordinator()
    var exits = 0
    coordinator.requestExit = { exits += 1 }
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    fixture.instant = executorDate("2026-10-18T07:01:00Z")
    coordinator.notify(.timer); await coordinator.waitUntilIdle()
    #expect(exits == 0 && !coordinator.exitRequested)
    #expect(await fixture.backend.count("activate") == 2)
}

@Test @MainActor func automationExecutorBusyCheckpointDoesNotSelfRetryAndSurvivesRestart() async throws {
    let fixture = try ExecutorFixture(); defer { fixture.dispose() }
    await fixture.backend.failNext("activate", code: "busy")
    let first = try fixture.coordinator()
    first.notify(.start); await first.waitUntilIdle()
    #expect(first.checkpoint.deferredOccurrence != nil && first.checkpoint.pendingOccurrence == nil)
    #expect(first.nextCheckInterval() == 5)
    first.notify(.configuration); await first.waitUntilIdle()
    #expect(await fixture.backend.count("activate") == 1)
    let second = try fixture.coordinator()
    second.notify(.start); await second.waitUntilIdle()
    #expect(await fixture.backend.count("activate") == 2)
    #expect(second.checkpoint.deferredOccurrence == nil)
    #expect(second.checkpoint.recentResults.last?.outcome == .applied)
}

@Test @MainActor func automationExecutorNewerTriggerSupersedesDeferredOccurrence() async throws {
    let rules = [AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: executorTarget),
                 AutomationRule(trigger: .daily(hour: 8, minute: 0), targetID: executorOther)]
    let fixture = try ExecutorFixture(rules: rules); defer { fixture.dispose() }
    await fixture.backend.failNext("activate", code: "busy")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    fixture.instant = executorDate("2026-10-17T08:01:00Z")
    coordinator.notify(.wake); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.targets() == [executorTarget, executorOther])
    #expect(coordinator.checkpoint.recentResults.last?.occurrence.targetID == executorOther)
}

@Test @MainActor func automationExecutorInterruptedWriterIsUncertainAndAppearanceRestartsAtBaseline() async throws {
    let rules = [AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: executorTarget),
                 AutomationRule(trigger: .appearance(.dark), targetID: executorOther)]
    let fixture = try ExecutorFixture(rules: rules); defer { fixture.dispose() }
    let document = try #require(try fixture.store.loadRules())
    var checkpoint = try #require(try fixture.store.loadRuntime())
    checkpoint.pendingOccurrence = AutomationOccurrence(ruleID: document.rules[0].id, targetID: executorTarget,
        scheduledAt: executorDate("2026-10-17T07:00:00Z"), ruleIndex: 0)
    _ = try fixture.store.saveRuntime(checkpoint, expectedRevision: checkpoint.revision)
    fixture.theme = .dark
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.recentResults.last?.outcome == .uncertain)
    #expect(coordinator.checkpoint.pendingOccurrence == nil)
    #expect(await fixture.backend.count("activate") == 0)
    fixture.noWriterProof = false
    let stop = try fixture.control.requestStop()
    coordinator.notify(.timer); await coordinator.waitUntilIdle()
    #expect(coordinator.acknowledgedStop == nil)
    #expect(coordinator.checkpoint.failureMessage?.contains("old writer") == true)
    fixture.noWriterProof = true
    coordinator.notify(.timer); await coordinator.waitUntilIdle()
    #expect(try fixture.control.hasAcknowledgment(for: stop, installation: fixture.identity))
}

@Test @MainActor func automationExecutorRechecksRuleAndInstallationAfterRead() async throws {
    let fixture = try ExecutorFixture(); defer { fixture.dispose() }
    await fixture.backend.hold("list")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start)
    try await fixture.backend.waitFor("list")
    fixture.identityValid = false
    await fixture.backend.release(); await coordinator.waitUntilIdle()
    #expect(fixture.identityChecks == 2)
    #expect(await fixture.backend.count("activate") == 0)
    #expect(coordinator.checkpoint.recentResults.last?.message?.contains("Installed app changed") == true)

    let changed = try ExecutorFixture(); defer { changed.dispose() }
    await changed.backend.hold("list")
    let another = try changed.coordinator()
    another.notify(.start)
    try await changed.backend.waitFor("list")
    var rules = try #require(try changed.store.loadRules())
    rules.rules.removeAll()
    _ = try changed.store.saveRules(rules, expectedRevision: rules.revision, now: changed.instant)
    await changed.backend.release(); await another.waitUntilIdle()
    #expect(await changed.backend.count("activate") == 0)
    #expect(another.checkpoint.deferredOccurrence == nil)
}

@Test @MainActor func automationExecutorCoalescedTimerIsRetainedAndReadOnlyWorkSkipsObsoleteTrigger() async throws {
    let rules = [AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: executorTarget),
                 AutomationRule(trigger: .daily(hour: 8, minute: 0), targetID: executorOther)]
    let fixture = try ExecutorFixture(rules: rules); defer { fixture.dispose() }
    await fixture.backend.hold("list")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start)
    try await fixture.backend.waitFor("list")
    fixture.instant = executorDate("2026-10-17T08:00:00Z")
    coordinator.notify(.configuration)
    coordinator.notify(.timer)
    await fixture.backend.release(); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.targets() == [executorOther])
    #expect(coordinator.checkpoint.recentResults.last?.occurrence.scheduledAt == fixture.instant)
}

@Test @MainActor func automationExecutorOwnCheckpointEventsDoNotPostponeTimer() async throws {
    let fixture = try ExecutorFixture(); defer { fixture.dispose() }
    fixture.instant = executorDate("2026-10-17T06:59:50Z")
    let coordinator = try fixture.coordinator()
    var intervals: [TimeInterval] = []
    coordinator.reschedule = { intervals.append($0) }
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(intervals == [10])
    let revision = coordinator.checkpoint.revision
    coordinator.notify(.configuration); await coordinator.waitUntilIdle()
    #expect(intervals == [10] && coordinator.checkpoint.revision == revision)
    fixture.instant = executorDate("2026-10-17T06:59:51Z")
    coordinator.notify(.timer); await coordinator.waitUntilIdle()
    #expect(try fixture.store.loadRuntime()?.revision == revision)
    fixture.instant = executorDate("2026-10-17T07:00:00Z")
    coordinator.notify(.configuration)
    coordinator.notify(.timer)
    await coordinator.waitUntilIdle()
    #expect(await fixture.backend.count("activate") == 1)
}

@Test @MainActor func automationExecutorMalformedSettingsFailureIsVisibleAndRepairable() async throws {
    let rules = [AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: executorTarget),
                 AutomationRule(trigger: .appearance(.dark), targetID: executorOther)]
    let fixture = try ExecutorFixture(rules: rules); defer { fixture.dispose() }
    fixture.theme = .dark
    let rulesURL = fixture.root.appendingPathComponent("rules.json")
    let original = try Data(contentsOf: rulesURL)
    try Data(#"{"version":99}"#.utf8).write(to: rulesURL, options: .atomic)
    let coordinator = try fixture.coordinator()
    var exits = 0
    coordinator.requestExit = { exits += 1 }
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.failureMessage?.contains("99") == true)
    #expect(try fixture.store.loadRuntime()?.failureMessage == coordinator.checkpoint.failureMessage)
    #expect(coordinator.nextCheckInterval() == 60)
    #expect(exits == 0 && !coordinator.exitRequested)
    try original.write(to: rulesURL, options: .atomic)
    coordinator.notify(.configuration); await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.failureMessage == nil)
    #expect(await fixture.backend.targets() == [executorTarget])
}

@Test @MainActor func automationExecutorCheckpointFailureDoesNotRelabelCommittedWrite() async throws {
    let fixture = try ExecutorFixture(); defer { fixture.dispose() }
    await fixture.backend.hold("activate")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start)
    try await fixture.backend.waitFor("activate")
    let descriptor = open(fixture.root.appendingPathComponent("runtime.lock").path, O_RDWR | O_CLOEXEC)
    #expect(descriptor >= 0)
    defer { close(descriptor) }
    #expect(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
    await fixture.backend.release(); await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.recentResults.last?.outcome == .applied)
    #expect(coordinator.checkpoint.failureMessage != nil)
    #expect(flock(descriptor, LOCK_UN) == 0)
    coordinator.notify(.timer); await coordinator.waitUntilIdle()
    #expect(try fixture.store.loadRuntime()?.recentResults.last?.outcome == .applied)
    #expect(await fixture.backend.count("activate") == 1)
}

@Test @MainActor func automationExecutorDelayedFirstLaunchCatchesClockButNotAppearance() async throws {
    let rules = [AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: executorTarget),
                 AutomationRule(trigger: .appearance(.dark), targetID: executorOther)]
    let fixture = try ExecutorFixture(rules: rules, baseline: false); defer { fixture.dispose() }
    fixture.theme = .dark
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.targets() == [executorTarget])
}

@Test @MainActor func automationPresetSwitchDiscardsDeferredRuleAndRebaselinesAppearance() async throws {
    let fixture = try ExecutorFixture(); defer { fixture.dispose() }
    var document = try #require(try fixture.store.loadRules())
    let alternate = AutomationPreset(name: "Alternate", rules: [
        AutomationRule(trigger: .appearance(.dark), targetID: executorOther),
        AutomationRule(trigger: .daily(hour: 8, minute: 0), targetID: executorOther)])
    document.presets.append(alternate)
    document = try fixture.store.saveRules(document, expectedRevision: document.revision,
        now: executorDate("2026-10-17T06:30:00Z"))
    await fixture.backend.failNext("activate", code: "busy")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.deferredOccurrence != nil)
    fixture.instant = executorDate("2026-10-17T07:02:00Z"); fixture.theme = .dark
    document.activePresetID = alternate.id
    _ = try fixture.store.saveRules(document, expectedRevision: document.revision, now: fixture.instant)
    coordinator.notify(.configuration); coordinator.notify(.appearance)
    await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.deferredOccurrence == nil)
    #expect(await fixture.backend.targets() == [executorTarget])
    fixture.instant = executorDate("2026-10-17T07:03:00Z"); fixture.theme = .light
    coordinator.notify(.appearance); await coordinator.waitUntilIdle()
    fixture.instant = executorDate("2026-10-17T07:04:00Z"); fixture.theme = .dark
    coordinator.notify(.appearance); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.targets() == [executorTarget, executorOther])
    fixture.instant = executorDate("2026-10-17T08:00:00Z")
    coordinator.notify(.timer); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.targets() == [executorTarget, executorOther, executorOther])
}

@Test @MainActor func automationPresetSwitchDuringAwaitedReadNeverStartsOldPreset() async throws {
    let fixture = try ExecutorFixture(); defer { fixture.dispose() }
    var document = try #require(try fixture.store.loadRules())
    let alternate = AutomationPreset(name: "Alternate", rules: [
        AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: executorOther)])
    document.presets.append(alternate)
    document = try fixture.store.saveRules(document, expectedRevision: document.revision,
        now: executorDate("2026-10-17T06:30:00Z"))
    await fixture.backend.hold("list")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); try await fixture.backend.waitFor("list")
    document.activePresetID = alternate.id
    _ = try fixture.store.saveRules(document, expectedRevision: document.revision, now: fixture.instant)
    await fixture.backend.release(); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.count("activate") == 0)
    #expect(coordinator.checkpoint.deferredOccurrence == nil)
}

@Test @MainActor func automationPresetInactiveEditDuringReadKeepsActiveOccurrenceEligible() async throws {
    let fixture = try ExecutorFixture(); defer { fixture.dispose() }
    var document = try #require(try fixture.store.loadRules())
    document.presets.append(AutomationPreset(name: "Inactive", rules: [
        AutomationRule(trigger: .daily(hour: 9, minute: 0), targetID: executorOther)]))
    document = try fixture.store.saveRules(document, expectedRevision: document.revision,
        now: executorDate("2026-10-17T06:30:00Z"))
    await fixture.backend.hold("list")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); try await fixture.backend.waitFor("list")
    document.presets[1].rules[0].targetID = executorTarget
    _ = try fixture.store.saveRules(document, expectedRevision: document.revision, now: fixture.instant)
    await fixture.backend.release(); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.targets() == [executorTarget])
    #expect(coordinator.checkpoint.recentResults.last?.outcome == .applied)
}

@Test @MainActor func automationLocationEffectsAreCoalescedAndNeverWriteUserRules() async throws {
    let fixture = try ExecutorFixture(); defer { fixture.dispose() }
    var document = try #require(try fixture.store.loadRules())
    document.autoUpdateLocation = true
    document.rules.append(AutomationRule(trigger: .solarAltitude(degrees: -6, direction: .falling), targetID: executorOther))
    _ = try fixture.store.saveRules(document, expectedRevision: document.revision,
        now: executorDate("2026-10-17T06:30:00Z"))
    let rulesBytes = try Data(contentsOf: fixture.root.appendingPathComponent("rules.json"))
    let coordinator = try fixture.coordinator()
    var requests: [Bool] = []
    coordinator.locationRequestHandler = { requests.append($0) }
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(requests == [true] && coordinator.checkpoint.locationState.status == .requesting)
    #expect(await fixture.backend.targets() == [executorTarget]) // Daily keeps working without solar location.
    coordinator.notify(.wake); coordinator.notify(.clock); await coordinator.waitUntilIdle()
    #expect(requests == [true])
    coordinator.updateLocation(.fix(AutomationLocationFix(latitude: 0, longitude: 0, timestamp: fixture.instant,
        horizontalAccuracy: 1000, systemTimeZoneID: fixture.systemTimeZone.identifier)))
    await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.locationState.status == .ready)
    #expect(coordinator.checkpoint.locationState.solarContextBaseline == fixture.instant)
    #expect(try Data(contentsOf: fixture.root.appendingPathComponent("rules.json")) == rulesBytes)
    fixture.instant.addTimeInterval(3600)
    coordinator.notify(.timer); await coordinator.waitUntilIdle()
    #expect(requests == [true, true])
    let stop = try fixture.control.requestStop()
    coordinator.notify(.configuration); await coordinator.waitUntilIdle()
    #expect(requests == [true, true, false])
    #expect(try fixture.control.hasAcknowledgment(for: stop, installation: fixture.identity))
}

@Test @MainActor func automationManualBarrierDrainsWriterDropsDeferredAndResumesOnlyFutureEvents() async throws {
    let rules = [AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: executorTarget),
                 AutomationRule(trigger: .daily(hour: 8, minute: 0), targetID: executorOther)]
    let fixture = try ExecutorFixture(rules: rules); defer { fixture.dispose() }
    await fixture.backend.hold("activate")
    let coordinator = try fixture.coordinator()
    var exits = 0
    coordinator.requestExit = { exits += 1 }
    coordinator.notify(.start); try await fixture.backend.waitFor("activate")
    let descriptor = open(fixture.root.appendingPathComponent("manual.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    #expect(descriptor >= 0)
    defer { close(descriptor) }
    #expect(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
    let request = AutomationManualRequest(requestedAt: fixture.instant, ownerPID: getpid())
    try fixture.control.publishManualRequest(request)
    coordinator.notify(.configuration)
    let session = try #require(try fixture.control.session())
    #expect(try !fixture.control.manualReady(for: request, session: session))
    await fixture.backend.release(); await coordinator.waitUntilIdle()
    #expect(try fixture.control.manualReady(for: request, session: session))
    #expect(coordinator.nextCheckInterval() == 60)
    let revision = coordinator.checkpoint.revision
    coordinator.notify(.configuration); await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.revision == revision)
    fixture.instant = executorDate("2026-10-17T07:03:00Z")
    try fixture.control.completeManual(request, at: fixture.instant)
    #expect(flock(descriptor, LOCK_UN) == 0)
    coordinator.notify(.configuration); await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.handledManualRequestID == request.requestID)
    #expect(coordinator.checkpoint.deferredOccurrence == nil)
    #expect(await fixture.backend.targets() == [executorTarget])
    fixture.instant = executorDate("2026-10-17T08:00:00Z")
    coordinator.notify(.timer); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.targets() == [executorTarget, executorOther])
    #expect(exits == 0 && !coordinator.exitRequested)
}

@Test @MainActor func automationManualCompletionRetriesSavedAutomaticLocationWithoutSavingDraft() async throws {
    for mode in ["automatic", "manual", "disabled", "no-solar"] {
        var rules = [AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: executorTarget)]
        if mode != "no-solar" {
            rules.append(AutomationRule(trigger: .solarAltitude(degrees: -6, direction: .falling), targetID: executorOther))
        }
        let fixture = try ExecutorFixture(rules: rules, enabled: mode != "disabled")
        defer { fixture.dispose() }
        var document = try #require(try fixture.store.loadRules())
        document.autoUpdateLocation = mode != "manual"
        document = try fixture.store.saveRules(document, expectedRevision: document.revision,
            now: executorDate("2026-10-17T06:30:00Z"))
        let rulesBytes = try Data(contentsOf: fixture.root.appendingPathComponent("rules.json"))
        var runtime = try #require(try fixture.store.loadRuntime())
        runtime.locationState = AutomationLocationState(status: .unavailable, lastAttemptAt: fixture.instant,
            failureMessage: "Synthetic previously unavailable authorization")
        _ = try fixture.store.saveRuntime(runtime, expectedRevision: runtime.revision, now: fixture.instant)

        let descriptor = open(fixture.root.appendingPathComponent("manual.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        #expect(descriptor >= 0)
        defer { close(descriptor) }
        #expect(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
        let request = AutomationManualRequest(requestedAt: fixture.instant, ownerPID: getpid())
        try fixture.control.publishManualRequest(request)
        // Authorization restoration starts a fresh helper behind this barrier;
        // the producing form may subsequently Cancel without saving its draft.
        let coordinator = try fixture.coordinator()
        var locationRequests: [Bool] = []
        coordinator.locationRequestHandler = { locationRequests.append($0) }
        coordinator.notify(.start); await coordinator.waitUntilIdle()
        #expect(locationRequests.isEmpty)
        #expect(coordinator.checkpoint.locationState.status == .unavailable)
        fixture.instant.addTimeInterval(5)
        try fixture.control.completeManual(request, at: fixture.instant)
        #expect(flock(descriptor, LOCK_UN) == 0)
        coordinator.notify(.configuration); await coordinator.waitUntilIdle()

        if mode == "automatic" {
            try #require(locationRequests == [true])
            #expect(coordinator.checkpoint.locationState.status == .requesting)
            coordinator.notify(.configuration); coordinator.notify(.timer)
            await coordinator.waitUntilIdle()
            #expect(locationRequests == [true])
            coordinator.updateLocation(.fix(AutomationLocationFix(latitude: 0, longitude: 0,
                timestamp: fixture.instant, horizontalAccuracy: 100,
                systemTimeZoneID: fixture.systemTimeZone.identifier)))
            await coordinator.waitUntilIdle()
            #expect(coordinator.checkpoint.locationState.status == .ready)
            fixture.instant.addTimeInterval(59)
            coordinator.notify(.configuration); coordinator.notify(.timer)
            await coordinator.waitUntilIdle()
            #expect(locationRequests == [true])
        } else { #expect(locationRequests.isEmpty) }
        #expect(coordinator.checkpoint.handledManualRequestID == request.requestID)
        #expect(await fixture.backend.count("activate") == 0)
        #expect(coordinator.checkpoint.alignment == nil)
        #expect(try fixture.store.loadRules()?.alignmentRequest == nil)
        #expect(try Data(contentsOf: fixture.root.appendingPathComponent("rules.json")) == rulesBytes)
    }
}

@Test @MainActor func automationLostManualOwnerBlocksWithoutStartingAnAutomaticWriter() async throws {
    let fixture = try ExecutorFixture(); defer { fixture.dispose() }
    let request = AutomationManualRequest(requestedAt: fixture.instant, ownerPID: getpid())
    try fixture.control.publishManualRequest(request)
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.count("activate") == 0)
    #expect(coordinator.checkpoint.failureMessage?.contains("did not complete") == true)
    #expect(coordinator.nextCheckInterval() == 60)
}

@Test @MainActor func automationManualBarrierDiscardsAnAlreadyDeferredBusyOccurrence() async throws {
    let fixture = try ExecutorFixture(); defer { fixture.dispose() }
    await fixture.backend.failNext("activate", code: "busy")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.deferredOccurrence != nil)
    let descriptor = open(fixture.root.appendingPathComponent("manual.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    #expect(descriptor >= 0)
    defer { close(descriptor) }
    #expect(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
    let request = AutomationManualRequest(requestedAt: fixture.instant, ownerPID: getpid())
    try fixture.control.publishManualRequest(request)
    coordinator.notify(.configuration); await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.deferredOccurrence == nil)
    fixture.instant.addTimeInterval(60)
    try fixture.control.completeManual(request, at: fixture.instant)
    #expect(flock(descriptor, LOCK_UN) == 0)
    coordinator.notify(.configuration); await coordinator.waitUntilIdle()
    fixture.instant.addTimeInterval(60)
    coordinator.notify(.timer); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.count("activate") == 1)
}

@Test @MainActor func automationLibraryBarrierResumesTheLatestDailyEventOnce() async throws {
    let fixture = try ExecutorFixture(rules: [
        AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: executorTarget),
        AutomationRule(trigger: .daily(hour: 7, minute: 1), targetID: executorOther)])
    defer { fixture.dispose() }
    fixture.instant = executorDate("2026-10-17T06:59:00Z")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    let lastCheck = coordinator.checkpoint.lastCheckedAt
    let descriptor = open(fixture.root.appendingPathComponent("manual.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    try #require(descriptor >= 0)
    defer { close(descriptor) }
    try #require(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
    let request = AutomationManualRequest(requestedAt: fixture.instant, ownerPID: getpid(), purpose: .libraryMutation)
    try fixture.control.publishManualRequest(request)
    coordinator.notify(.configuration); await coordinator.waitUntilIdle()
    let session = try #require(try fixture.control.session())
    #expect(try fixture.control.manualReady(for: request, session: session))
    fixture.instant = executorDate("2026-10-17T07:02:00Z")
    coordinator.notify(.timer); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.count("activate") == 0)
    #expect(coordinator.checkpoint.lastCheckedAt == lastCheck)
    try fixture.control.completeManual(request, at: fixture.instant)
    try #require(flock(descriptor, LOCK_UN) == 0)
    coordinator.notify(.configuration); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.targets() == [executorOther])
    #expect(coordinator.checkpoint.handledManualRequestID == request.requestID)
    #expect(coordinator.checkpoint.lastCheckedAt == fixture.instant)
    coordinator.notify(.configuration); coordinator.notify(.timer); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.targets() == [executorOther])
}

@Test @MainActor func automationLibraryBarrierPreservesAnObservedAppearanceTransition() async throws {
    let fixture = try ExecutorFixture(rules: [AutomationRule(trigger: .appearance(.dark), targetID: executorTarget)])
    defer { fixture.dispose() }
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    let lastCheck = coordinator.checkpoint.lastCheckedAt
    let descriptor = open(fixture.root.appendingPathComponent("manual.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    try #require(descriptor >= 0)
    defer { close(descriptor) }
    try #require(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
    let request = AutomationManualRequest(requestedAt: fixture.instant, ownerPID: getpid(), purpose: .libraryMutation)
    try fixture.control.publishManualRequest(request)
    coordinator.notify(.configuration); await coordinator.waitUntilIdle()
    fixture.instant.addTimeInterval(10); fixture.theme = .dark
    coordinator.notify(.appearance); await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.observedAppearance == .light)
    #expect(coordinator.checkpoint.lastCheckedAt == lastCheck)
    #expect(await fixture.backend.count("activate") == 0)
    try fixture.control.completeManual(request, at: fixture.instant)
    try #require(flock(descriptor, LOCK_UN) == 0)
    coordinator.notify(.configuration); await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.observedAppearance == .dark)
    #expect(await fixture.backend.targets() == [executorTarget])
    fixture.instant.addTimeInterval(10)
    coordinator.notify(.appearance); coordinator.notify(.timer); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.targets() == [executorTarget])
}

@Test @MainActor func automationLibraryBarrierRetainsAndRetriesDeferredBusyWork() async throws {
    let fixture = try ExecutorFixture(); defer { fixture.dispose() }
    await fixture.backend.failNext("activate", code: "busy")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    let deferred = try #require(coordinator.checkpoint.deferredOccurrence)
    let descriptor = open(fixture.root.appendingPathComponent("manual.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    try #require(descriptor >= 0)
    defer { close(descriptor) }
    try #require(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
    let request = AutomationManualRequest(requestedAt: fixture.instant, ownerPID: getpid(), purpose: .libraryMutation)
    try fixture.control.publishManualRequest(request)
    coordinator.notify(.configuration); await coordinator.waitUntilIdle()
    fixture.instant.addTimeInterval(10)
    coordinator.notify(.timer); await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.deferredOccurrence == deferred)
    #expect(await fixture.backend.count("activate") == 1)
    try fixture.control.completeManual(request, at: fixture.instant)
    try #require(flock(descriptor, LOCK_UN) == 0)
    coordinator.notify(.configuration); await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.deferredOccurrence == nil)
    #expect(coordinator.checkpoint.recentResults.last?.occurrence == deferred)
    #expect(coordinator.checkpoint.recentResults.last?.outcome == .applied)
    #expect(await fixture.backend.count("activate") == 2)
    coordinator.notify(.configuration); coordinator.notify(.timer); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.count("activate") == 2)
}

@Test @MainActor func automationLibraryBarrierPreservesLocationRequestsAndRetryBackoff() async throws {
    for inFlight in [true, false] {
        let fixture = try ExecutorFixture(rules: [
            AutomationRule(trigger: .solarAltitude(degrees: -6, direction: .falling), targetID: executorTarget)])
        defer { fixture.dispose() }
        fixture.instant = executorDate("2026-10-17T06:59:00Z")
        var document = try #require(try fixture.store.loadRules())
        document.autoUpdateLocation = true
        _ = try fixture.store.saveRules(document, expectedRevision: document.revision,
            now: executorDate("2026-10-17T06:30:00Z"))
        if !inFlight {
            var runtime = try #require(try fixture.store.loadRuntime())
            runtime.locationState = AutomationLocationState(status: .unavailable, lastAttemptAt: fixture.instant,
                failureMessage: "Synthetic retry backoff")
            _ = try fixture.store.saveRuntime(runtime, expectedRevision: runtime.revision, now: fixture.instant)
        }
        let coordinator = try fixture.coordinator()
        var locationRequests: [Bool] = []
        coordinator.locationRequestHandler = { locationRequests.append($0) }
        coordinator.notify(.start); await coordinator.waitUntilIdle()
        let before = coordinator.checkpoint.locationState
        #expect(locationRequests == (inFlight ? [true] : []))
        let descriptor = open(fixture.root.appendingPathComponent("manual.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        try #require(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
        let request = AutomationManualRequest(requestedAt: fixture.instant, ownerPID: getpid(), purpose: .libraryMutation)
        try fixture.control.publishManualRequest(request)
        coordinator.notify(.configuration); await coordinator.waitUntilIdle()
        fixture.instant.addTimeInterval(10)
        let fix = AutomationLocationFix(latitude: 0, longitude: 0, timestamp: fixture.instant,
            horizontalAccuracy: 100, systemTimeZoneID: fixture.systemTimeZone.identifier)
        if inFlight { coordinator.updateLocation(.fix(fix)) }
        else { coordinator.notify(.timer) }
        await coordinator.waitUntilIdle()
        #expect(coordinator.checkpoint.locationState == before)
        #expect(locationRequests == (inFlight ? [true] : []))
        try fixture.control.completeManual(request, at: fixture.instant)
        try #require(flock(descriptor, LOCK_UN) == 0)
        coordinator.notify(.configuration); await coordinator.waitUntilIdle()
        if inFlight {
            #expect(coordinator.checkpoint.locationState.status == .ready)
            #expect(coordinator.checkpoint.locationState.fix == fix)
        } else { #expect(coordinator.checkpoint.locationState == before) }
        coordinator.notify(.configuration); coordinator.notify(.timer); await coordinator.waitUntilIdle()
        #expect(locationRequests == (inFlight ? [true] : []))
        #expect(await fixture.backend.count("activate") == 0)
    }
}
