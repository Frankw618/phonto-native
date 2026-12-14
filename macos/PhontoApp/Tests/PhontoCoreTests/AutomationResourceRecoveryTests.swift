import Darwin
import Foundation
import Testing
@testable import PhontoCore

private let recoveryTarget = "11111111-0000-5000-8000-000000000001"
private let recoveryOther = "11111111-0000-5000-8000-000000000002"
private func recoveryDate(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }

private actor RecoveryBackend: WallpaperBackend {
    var calls: [(String, [String])] = []
    var targetState = "missing"
    var canRepair = true
    var supportsRecovery = true
    var ownershipChanged = false
    var previewAction = "repair"
    var previewTarget = recoveryTarget
    var failure: (String, String)?
    var failureCount = 0
    var leaveMissing = false
    var partialRepair = false
    var loseResourcesDuringActivation = false
    var resourceReloadWarning: String?
    var activationStatus = "activated"
    var varyPlanTokens = false
    var committedRepairs = 0
    var heldStep: String?
    var gate: CheckedContinuation<Void, Never>?
    var activationFailureClient: BackendClient?
    var catalogState = "compatible"

    func configure(_ mode: String) {
        switch mode {
        case "ready": targetState = "ready"
        case "noCopy": canRepair = false
        case "noSupport": supportsRecovery = false
        case "ownership": ownershipChanged = true
        case "unsafe": targetState = "unsafe"
        case "blocked": previewAction = "blocked"
        case "wrongScope": previewTarget = recoveryOther
        case "leaveMissing": leaveMissing = true
        case "partial": partialRepair = true
        case "raceMissing": targetState = "ready"; loseResourcesDuringActivation = true
        case "missingAgain": targetState = "missing"
        case "warning": resourceReloadWarning = "Synthetic wallpaper refresh warning"; activationStatus = "unchanged"
        case "varyTokens": varyPlanTokens = true
        case "catalogUpgrade": catalogState = "upgrade_required"; activationStatus = "unchanged"
        case "catalogLegacy": catalogState = ""
        case "catalogCompatible": catalogState = "compatible"
        default: break
        }
    }
    func fail(_ step: String, code: String, times: Int = 1) { failure = (step, code); failureCount = times }
    func failActivationThroughWire(_ client: BackendClient) { activationFailureClient = client }
    func hold(_ step: String) { heldStep = step }
    func release() { gate?.resume(); gate = nil }
    func count(_ step: String) -> Int { calls.filter { $0.0 == step }.count }
    func steps() -> [String] { calls.map(\.0) }
    func arguments(_ step: String) -> [[String]] { calls.filter { $0.0 == step }.map(\.1) }
    func targets() -> [String] { calls.filter { $0.0 == "activate" }.map { $0.1[1] } }
    func repairCommits() -> Int { committedRepairs }
    func waitFor(_ step: String) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while count(step) == 0 || (heldStep == step && gate == nil) {
            guard ContinuousClock.now < deadline else { throw AutomationStoreError.io("Recovery fixture did not reach its gate.") }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
    func performRequest(_ arguments: [String], expectedCommand: String,
             progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        let step = expectedCommand == "resources" ? (arguments.contains("--dry-run") ? "preview" : "repair") : expectedCommand
        calls.append((step, arguments))
        if heldStep == step {
            await withCheckedContinuation { gate = $0 }
            heldStep = nil
        }
        if step == "activate", let client = activationFailureClient {
            activationFailureClient = nil
            if loseResourcesDuringActivation { targetState = "missing" }
            // Exercise the real NDJSON/exit/drain adapter, using the fixture
            // asserted against Rust's missing-resource Reporter output.
            return try await client.run(arguments, command: .activate)
        }
        if failure?.0 == step {
            let code = failure!.1; failureCount -= 1
            if failureCount == 0 { failure = nil }
            if step == "activate", loseResourcesDuringActivation { targetState = "missing" }
            throw BackendFailure(code: code, message: "Synthetic recovery failure: \(code)")
        }
        var value: [String: Any] = ["version": 1, "type": "result", "command": expectedCommand]
        if step == "list" {
            if !catalogState.isEmpty {
                value["catalog_compatibility"] = ["state": catalogState, "local_version": catalogState == "compatible" ? 2 : 1,
                    "system_version": 2, "can_upgrade": false]
            }
            value["backend_state"] = "ready"
            value["capabilities"] = ["activation_v1": true, "resource_maintenance_v1": supportsRecovery]
            value["items"] = [recoveryTarget, recoveryOther].map { id -> [String: Any] in
                ["id": id, "name": "Synthetic wallpaper", "resource_state": id == recoveryTarget ? targetState : "ready",
                 "selection": "not_selected", "can_delete": true, "video_path": "/fixture/\(id).mov",
                 "ownership_changed": id == recoveryTarget && ownershipChanged,
                 "can_repair": id == recoveryTarget && canRepair && targetState == "missing" && !ownershipChanged,
                 "protection_state": "protected"]
            }
        } else if expectedCommand == "resources" {
            let action = step == "preview" ? previewAction : "repair"
            value["status"] = step == "preview" ? "planned" : (partialRepair ? "partial" : "completed")
            let token = varyPlanTokens ? "fixture-resource-plan-\(count("preview"))" : "fixture-resource-plan"
            var report: [String: Any] = ["plan_token": token, "protect_count": 0,
                "repair_count": action == "repair" ? 1 : 0, "unavailable_count": 0,
                "blocked_count": action == "blocked" ? 1 : 0, "durable_bytes": 16,
                "completed_count": step == "preview" ? 0 : 1,
                "items": [["id": previewTarget, "name": "Synthetic wallpaper", "action": action,
                    "bytes": action == "repair" ? 16 : 0]]]
            if step == "repair", partialRepair { report["failure"] = "Synthetic partial resource failure" }
            value["report"] = report
            if step == "repair", let resourceReloadWarning { value["reload_warning"] = resourceReloadWarning }
            if step == "repair" { committedRepairs += 1 }
            if step == "repair", !leaveMissing { targetState = "ready" }
        } else {
            value["status"] = activationStatus; value["asset_id"] = arguments[1]
            value["scope"] = "all_displays_and_spaces"; value["slots"] = ["desktop", "screen_saver"]
            value["changed_nodes"] = activationStatus == "unchanged" ? 0 : 2
        }
        return try BackendEvent.decode(JSONSerialization.data(withJSONObject: value))
    }
}

@MainActor private final class RecoveryFixture {
    let root: URL
    let store: AutomationStore
    let control: AutomationControl
    let backend = RecoveryBackend()
    let identity: AutomationAppIdentity
    var instant = recoveryDate("2026-10-17T07:01:00Z")
    var theme: AutomationAppearance = .light
    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("phonto-resource-automation-\(UUID())")
        store = AutomationStore(directory: root); control = AutomationControl(rootURL: root)
        let executable = AutomationExecutableIdentity(device: 1, inode: 1, sha256: String(repeating: "a", count: 64))
        identity = AutomationAppIdentity(appPath: "/synthetic/Phonto.app", version: "test", build: "1",
            sourceSHA256: String(repeating: "b", count: 64), device: 1, inode: 1, backend: executable, agent: executable)
        let active = recoveryDate("2026-10-17T06:00:00Z")
        _ = try store.saveRules(AutomationDocument(globalEnabled: true, activatedAt: active, rules: [
            AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: recoveryTarget, activatedAt: active),
            AutomationRule(trigger: .daily(hour: 8, minute: 0), targetID: recoveryOther, activatedAt: active)]),
            expectedRevision: nil, now: active)
        _ = try store.saveRuntime(AutomationRuntime(lastCheckedAt: recoveryDate("2026-10-17T06:59:00Z"),
            observedAppearance: .light), expectedRevision: nil, now: active)
    }
    func coordinator() throws -> AutomationExecutionCoordinator {
        try AutomationExecutionCoordinator(storage: store, control: control,
            session: control.publishSession(identity: identity), backend: backend,
            validateInstallation: {}, now: { [self] in instant }, appearance: { [self] in theme },
            timeZone: { TimeZone(secondsFromGMT: 0)! })
    }
    @discardableResult func align(resume: Bool = false) throws -> AutomationDocument {
        var document = try #require(try store.loadRules())
        document.requestAlignment(at: instant, resumingResourcePause: resume)
        return try store.saveRules(document, expectedRevision: document.revision, now: instant)
    }
    func dispose() { try? FileManager.default.removeItem(at: root) }
}

@Test @MainActor func automationResourceRecoveryRestoresVerifiesAndActivatesOnlyScopedWinner() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.steps() == ["list", "preview", "repair", "list", "activate"])
    #expect(await fixture.backend.arguments("preview") == [BackendArguments.maintainResources(ids: [recoveryTarget], dryRun: true)])
    #expect(await fixture.backend.arguments("repair") == [BackendArguments.maintainResources(ids: [recoveryTarget], dryRun: false,
        planToken: "fixture-resource-plan")])
    #expect(await fixture.backend.targets() == [recoveryTarget])
    #expect(coordinator.checkpoint.resourceRecovery == nil)
    #expect(coordinator.checkpoint.pendingOccurrence == nil)
    #expect(try fixture.store.loadRules()?.globalEnabled == true)
}

@Test @MainActor func automationResourceRecoveryHealthyTargetNeverBackfills() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    await fixture.backend.configure("ready")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.steps() == ["list", "activate"])
}

@Test(arguments: ["ready", "missing", "legacy"])
@MainActor func catalogCompatibilityStopsAutomationBeforeUnchangedOrResourceRepair(_ mode: String) async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    if mode == "ready" { await fixture.backend.configure("ready") }
    await fixture.backend.configure(mode == "legacy" ? "catalogLegacy" : "catalogUpgrade")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.steps() == ["list"])
    #expect(coordinator.checkpoint.recentResults.last?.outcome == .failed)
    #expect(coordinator.checkpoint.pendingOccurrence == nil)
    #expect(try fixture.store.loadRules()?.globalEnabled == true)
}

@Test @MainActor func catalogRepairResumesOnlyFutureRulesWithoutChangingSavedSettings() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    await fixture.backend.configure("ready"); await fixture.backend.configure("catalogUpgrade")
    let before = try fixture.store.loadRules()
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    await fixture.backend.configure("catalogCompatible")
    coordinator.notify(.timer); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.count("activate") == 0)
    fixture.instant = recoveryDate("2026-10-17T08:01:00Z")
    coordinator.notify(.timer); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.targets() == [recoveryOther])
    #expect(try fixture.store.loadRules() == before)
}

@Test(arguments: ["not_found", "validation_failed", "unsafe_entry"])
@MainActor func automationResourceRecoveryActivationRaceRepairsOnceAfterFreshMissingEvidence(_ code: String) async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    await fixture.backend.configure("raceMissing")
    await fixture.backend.fail("activate", code: code)
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.steps() == ["list", "activate", "list", "preview", "repair", "list", "activate"])
    #expect(coordinator.checkpoint.resourceRecovery == nil)
    #expect(coordinator.checkpoint.recentResults.last?.outcome == .applied)
    #expect(await fixture.backend.count("repair") == 1)
}

@Test(arguments: ["catalogUpgrade", "catalogLegacy"])
@MainActor func catalogCompatibilityRecheckedAfterActivationFailurePreventsResourceWrites(_ mode: String) async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    let saved = try fixture.store.loadRules()
    await fixture.backend.configure("raceMissing")
    await fixture.backend.fail("activate", code: "not_found")
    await fixture.backend.hold("activate")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start)
    try await fixture.backend.waitFor("activate")
    await fixture.backend.configure(mode)
    await fixture.backend.release(); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.steps() == ["list", "activate", "list"])
    #expect(await fixture.backend.repairCommits() == 0)
    #expect(coordinator.checkpoint.recentResults.last?.outcome == .failed)
    #expect(coordinator.checkpoint.pendingOccurrence == nil)
    #expect(coordinator.checkpoint.resourceRecovery == nil && coordinator.checkpoint.lastResourceRepair == nil)
    #expect(try fixture.store.loadRules() == saved)
}

@Test @MainActor func automationResourceRecoveryConsumesActualRustMissingResourceWireError() async throws {
    var sourceRoot = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { sourceRoot.deleteLastPathComponent() }
    let wireURL = sourceRoot.appendingPathComponent("tests/fixtures/protocol/activation-missing-resource-error.json")
    let object = try JSONSerialization.jsonObject(with: Data(contentsOf: wireURL))
    let line = String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    await fixture.backend.configure("raceMissing")
    let helperDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("phonto-rust-wire-\(UUID())")
    try FileManager.default.createDirectory(at: helperDirectory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: helperDirectory) }
    let helper = helperDirectory.appendingPathComponent("fixture-helper")
    try Data("""
    #!/bin/sh
    cat <<'PHONTO_RUST_WIRE_ERROR'
    \(line)
    PHONTO_RUST_WIRE_ERROR
    exit 1
    """.utf8).write(to: helper)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
    await fixture.backend.failActivationThroughWire(BackendClient(executable: helper))
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.steps() == ["list", "activate", "list", "preview", "repair", "list", "activate"])
    #expect(await fixture.backend.count("repair") == 1)
    #expect(coordinator.checkpoint.resourceRecovery == nil)
    #expect(coordinator.checkpoint.recentResults.last?.outcome == .applied)
}

@Test @MainActor func automationResourceRecoveryDoesNotReplayAnUnfinishedBackendTransaction() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    await fixture.backend.configure("raceMissing")
    await fixture.backend.fail("activate", code: "recovery_required")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.steps() == ["list", "activate"])
    #expect(await fixture.backend.count("repair") == 0)
    #expect(coordinator.checkpoint.recentResults.last?.outcome == .failed)
}

@Test @MainActor func automationResourceRecoverySecondActivationFailurePausesWithoutSecondRepair() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    await fixture.backend.configure("raceMissing")
    await fixture.backend.fail("activate", code: "not_found", times: 2)
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.resourceRecovery?.phase == .paused)
    #expect(await fixture.backend.count("repair") == 1)
    #expect(await fixture.backend.count("activate") == 2)
}

@Test @MainActor func automationResourceRecoveryUncertainActivationNeverReplays() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    await fixture.backend.configure("raceMissing")
    await fixture.backend.fail("activate", code: "protocol_error")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.steps() == ["list", "activate"])
    #expect(coordinator.checkpoint.recentResults.last?.outcome == .uncertain)
}

@Test @MainActor func automationResourceRecoveryBudgetSurvivesBusyActivationAndRestart() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    await fixture.backend.fail("activate", code: "busy")
    let initial = try fixture.coordinator()
    initial.notify(.start); await initial.waitUntilIdle()
    #expect(initial.checkpoint.deferredOccurrence != nil)
    #expect(initial.checkpoint.lastResourceRepair != nil)
    await fixture.backend.configure("missingAgain")
    let restarted = try fixture.coordinator()
    restarted.notify(.start); await restarted.waitUntilIdle()
    #expect(restarted.checkpoint.resourceRecovery?.phase == .paused)
    #expect(await fixture.backend.count("repair") == 1)
    #expect(await fixture.backend.count("activate") == 1)
}

@Test @MainActor func automationResourceRecoveryRefreshWarningSurvivesBusyRestartAndUnchangedActivation() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    await fixture.backend.configure("warning")
    await fixture.backend.fail("activate", code: "busy")
    let initial = try fixture.coordinator()
    initial.notify(.start); await initial.waitUntilIdle()
    let restarted = try fixture.coordinator()
    restarted.notify(.start); await restarted.waitUntilIdle()
    #expect(restarted.checkpoint.resourceRecovery == nil)
    #expect(restarted.checkpoint.recentResults.last?.outcome == .skipped)
    #expect(restarted.checkpoint.recentResults.last?.message == "Synthetic wallpaper refresh warning")
    #expect(await fixture.backend.count("repair") == 1)
}

@Test @MainActor func automationResourceRecoveryUnrelatedActivationFailureCannotAuthorizeRepair() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    await fixture.backend.configure("ready")
    await fixture.backend.fail("activate", code: "validation_failed")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.steps() == ["list", "activate", "list"])
    #expect(coordinator.checkpoint.resourceRecovery == nil)
    #expect(coordinator.checkpoint.recentResults.last?.outcome == .failed)
}

@Test(arguments: ["noCopy", "noSupport", "ownership", "unsafe", "blocked", "wrongScope"])
@MainActor func automationResourceRecoveryUnavailableOrUnverifiablePausesWithoutFallback(_ mode: String) async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    await fixture.backend.configure(mode)
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.resourceRecovery?.phase == .paused)
    #expect(coordinator.checkpoint.resourceRecovery?.targetID == recoveryTarget)
    #expect(await fixture.backend.count("repair") == 0)
    #expect(await fixture.backend.count("activate") == 0)
    fixture.instant.addTimeInterval(3600)
    coordinator.notify(.timer); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.count("list") == 1)
    #expect(coordinator.nextCheckInterval() == 60)
    #expect(try fixture.store.loadRules()?.globalEnabled == true)
}

@Test(arguments: ["unsafe_entry", "protocol_error", "recovery_required"])
@MainActor func automationResourceRecoveryFailedWritePausesWithoutAutomaticRetry(_ code: String) async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    await fixture.backend.fail("repair", code: code)
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.resourceRecovery?.phase == .paused)
    #expect(coordinator.checkpoint.recentResults.last?.outcome == (code == "protocol_error" ? .uncertain : .failed))
    for _ in 0..<3 { coordinator.notify(.timer); await coordinator.waitUntilIdle() }
    #expect(await fixture.backend.count("repair") == 1)
    #expect(await fixture.backend.count("activate") == 0)
}

@Test(arguments: ["preview", "repair"])
@MainActor func automationResourceRecoveryBusyDefersWithFreshPreviewInsteadOfPausing(_ step: String) async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    await fixture.backend.fail(step, code: "busy")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.resourceRecovery == nil)
    #expect(coordinator.checkpoint.deferredOccurrence != nil)
    #expect(coordinator.nextCheckInterval() <= 5)
    let firstPreviewCount = await fixture.backend.count("preview")
    coordinator.notify(.configuration); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.count("preview") == firstPreviewCount)
    coordinator.notify(.timer); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.count("preview") == 2)
    #expect(await fixture.backend.targets() == [recoveryTarget])
}

@Test @MainActor func automationResourceRecoveryPartialResultPausesEvenWhenTargetBecomesReady() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    await fixture.backend.configure("partial")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.resourceRecovery?.phase == .paused)
    #expect(coordinator.checkpoint.resourceRecovery?.message?.contains("partial") == true)
    #expect(await fixture.backend.count("activate") == 0)
    #expect(await fixture.backend.count("list") == 1)
}

@Test(arguments: ["preview", "repair"])
@MainActor func automationResourceRecoveryCatalogConflictDefersWithoutCommitAndUsesFreshToken(_ step: String) async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    await fixture.backend.configure("varyTokens")
    await fixture.backend.fail(step, code: "catalog_changed")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.resourceRecovery == nil)
    #expect(coordinator.checkpoint.pendingOccurrence == nil)
    #expect(coordinator.checkpoint.deferredOccurrence != nil)
    #expect(coordinator.checkpoint.lastResourceRepair == nil)
    #expect(await fixture.backend.repairCommits() == 0)
    #expect(await fixture.backend.count("activate") == 0)
    #expect(coordinator.nextCheckInterval() <= 5)
    coordinator.notify(.configuration); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.count("preview") == 1)
    coordinator.notify(.timer); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.count("preview") == 2)
    #expect(await fixture.backend.repairCommits() == 1)
    #expect(await fixture.backend.targets() == [recoveryTarget])
    let confirmations = await fixture.backend.arguments("repair")
    #expect(confirmations.last == BackendArguments.maintainResources(ids: [recoveryTarget], dryRun: false,
        planToken: "fixture-resource-plan-2"))
    if step == "repair" {
        #expect(confirmations.first == BackendArguments.maintainResources(ids: [recoveryTarget], dryRun: false,
            planToken: "fixture-resource-plan-1"))
    }
}

@Test @MainActor func automationResourceRecoveryMustVerifyReadyAfterOneRepair() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    await fixture.backend.configure("leaveMissing")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.count("repair") == 1)
    #expect(await fixture.backend.count("list") == 2)
    #expect(await fixture.backend.count("activate") == 0)
    #expect(coordinator.checkpoint.resourceRecovery?.phase == .paused)
}

@Test(arguments: ["preview", "repair"])
@MainActor func automationResourceRecoveryStopDrainsAndNeverActivates(_ step: String) async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    await fixture.backend.hold(step)
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); try await fixture.backend.waitFor(step)
    let request = try fixture.control.requestStop()
    #expect(try !fixture.control.hasAcknowledgment(for: request, installation: fixture.identity))
    await fixture.backend.release(); await coordinator.waitUntilIdle()
    #expect(try fixture.control.hasAcknowledgment(for: request, installation: fixture.identity))
    #expect(await fixture.backend.count("repair") == (step == "repair" ? 1 : 0))
    #expect(await fixture.backend.count("activate") == 0)
    #expect(coordinator.checkpoint.pendingOccurrence == nil)
}

@Test @MainActor func automationResourceRecoveryRechecksEditedIntentAfterWriterDrains() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    _ = try fixture.align()
    await fixture.backend.hold("repair")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); try await fixture.backend.waitFor("repair")
    var document = try #require(try fixture.store.loadRules())
    document.rules[0].targetID = recoveryOther
    document.requestAlignment(at: fixture.instant)
    _ = try fixture.store.saveRules(document, expectedRevision: document.revision, now: fixture.instant)
    await fixture.backend.release(); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.targets() == [recoveryOther])
    #expect(await fixture.backend.count("repair") == 1)
}

@Test @MainActor func automationResourceRecoveryManualBarrierWaitsForRepairAndBlocksActivation() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    await fixture.backend.hold("repair")
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); try await fixture.backend.waitFor("repair")
    let descriptor = open(fixture.root.appendingPathComponent("manual.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    try #require(descriptor >= 0); defer { close(descriptor) }
    try #require(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
    let request = AutomationManualRequest(requestedAt: fixture.instant, ownerPID: getpid(), purpose: .libraryMutation)
    try fixture.control.publishManualRequest(request)
    let session = try #require(try fixture.control.session())
    #expect(try !fixture.control.manualReady(for: request, session: session))
    await fixture.backend.release(); await coordinator.waitUntilIdle()
    #expect(try fixture.control.manualReady(for: request, session: session))
    #expect(await fixture.backend.count("activate") == 0)
    try fixture.control.completeManual(request, at: fixture.instant)
    try #require(flock(descriptor, LOCK_UN) == 0)
    coordinator.notify(.configuration); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.targets() == [recoveryTarget])
    #expect(await fixture.backend.count("repair") == 1)
}

@Test @MainActor func automationResourceRecoveryPauseSurvivesRestartAndUnrelatedAlignmentUntilExplicitResume() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    await fixture.backend.fail("repair", code: "unsafe_entry")
    let initial = try fixture.coordinator()
    initial.notify(.start); await initial.waitUntilIdle()
    let paused = try #require(initial.checkpoint.resourceRecovery)
    let restarted = try fixture.coordinator()
    restarted.notify(.start); await restarted.waitUntilIdle()
    #expect(restarted.checkpoint.resourceRecovery == paused)
    var document = try #require(try fixture.store.loadRules())
    document.location = AutomationLocation(latitude: 32, longitude: -117, timeZoneIdentifier: "UTC", label: "Synthetic")
    document.requestAlignment(at: fixture.instant)
    _ = try fixture.store.saveRules(document, expectedRevision: document.revision, now: fixture.instant)
    restarted.notify(.configuration); restarted.notify(.location); await restarted.waitUntilIdle()
    #expect(restarted.checkpoint.resourceRecovery == paused)
    #expect(await fixture.backend.count("repair") == 1)
    _ = try fixture.align(resume: true)
    restarted.notify(.configuration); await restarted.waitUntilIdle()
    #expect(restarted.checkpoint.resourceRecovery == nil)
    #expect(await fixture.backend.targets() == [recoveryTarget])
    #expect(await fixture.backend.count("repair") == 2)
}

@Test @MainActor func automationResourceRecoveryInterruptedWriteBecomesPausedUncertainOnRestart() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.dispose() }
    let document = try fixture.align(resume: true)
    let request = try #require(document.alignmentRequest)
    let rule = document.rules[0]
    let occurrence = AutomationOccurrence(ruleID: rule.id, targetID: rule.targetID,
        scheduledAt: recoveryDate("2026-10-17T07:00:00Z"), ruleIndex: 0, alignmentRequestID: request.id)
    var runtime = try #require(try fixture.store.loadRuntime())
    runtime.pendingOccurrence = occurrence
    runtime.alignment = AutomationAlignmentState(request: request, phase: .applying, updatedAt: fixture.instant)
    runtime.resourceRecovery = AutomationResourceRecovery(phase: .repairing, targetID: recoveryTarget,
        alignmentRequestID: request.id, updatedAt: fixture.instant)
    _ = try fixture.store.saveRuntime(runtime, expectedRevision: runtime.revision, now: fixture.instant)
    let coordinator = try fixture.coordinator()
    coordinator.notify(.start); await coordinator.waitUntilIdle()
    #expect(coordinator.checkpoint.resourceRecovery?.phase == .paused)
    #expect(coordinator.checkpoint.recentResults.last?.outcome == .uncertain)
    #expect(await fixture.backend.steps().isEmpty)
    _ = try fixture.align(resume: true)
    coordinator.notify(.configuration); await coordinator.waitUntilIdle()
    #expect(await fixture.backend.targets() == [recoveryTarget])
    #expect(coordinator.checkpoint.resourceRecovery == nil)
}
