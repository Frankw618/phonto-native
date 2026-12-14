import AppKit
import Foundation
import SwiftUI
import Testing
import PhontoCore
@testable import PhontoManager

func compatibleCatalogFixture() -> CatalogCompatibility {
    try! JSONDecoder().decode(CatalogCompatibility.self, from: Data(#"{"state":"compatible","local_version":2,"system_version":2,"can_upgrade":false}"#.utf8))
}

/// Existing import fixtures begin after a successful library inspection.
@MainActor func catalogReadyFixture(_ store: AppStore) -> AppStore {
    store.catalogCompatibility = compatibleCatalogFixture()
    return store
}

private func catalogList(fromVersion: Int = 1, compatible: Bool = false, legacy: Bool = false) throws -> BackendEvent {
    let toVersion = fromVersion + 1
    var object: [String: Any] = ["version": 1, "type": "result", "command": "list", "backend_state": "ready",
        "items": [["id": "synthetic", "name": "Synthetic wallpaper", "resource_state": "ready", "selection": "selected",
            "selection_contexts": [["slot": "desktop", "scope": "all_spaces"]], "can_delete": false,
            "can_rename": true, "video_path": "/synthetic/video.mov"]]]
    if !legacy {
        object["capabilities"] = ["catalog_upgrade_v1": true, "activation_v1": true]
        object["catalog_compatibility"] = ["state": compatible ? "compatible" : "upgrade_required",
            "local_version": compatible ? toVersion : fromVersion, "system_version": toVersion, "can_upgrade": !compatible]
    }
    return try BackendEvent.decode(JSONSerialization.data(withJSONObject: object))
}

private func catalogResult(_ status: String = "planned", fromVersion: Int = 1, warning: Bool = false) throws -> BackendEvent {
    let toVersion = fromVersion + 1
    var object: [String: Any] = ["version": 1, "type": "result", "command": "catalog_upgrade", "status": status,
        "report": ["plan_token": "reviewed-catalog-token", "from_version": status == "unchanged" ? toVersion : fromVersion, "to_version": toVersion,
            "managed_count": 1, "changes_required": status != "unchanged"]]
    if status == "upgraded" { object["backup_id"] = "txn-catalog-fixture" }
    if warning { object["reload_warning"] = "Synthetic system reload failure." }
    return try BackendEvent.decode(JSONSerialization.data(withJSONObject: object))
}

@MainActor private final class CatalogManualGate: AutomationManualSelectionManaging {
    var active = false
    var completions = 0
    var failBegin = false
    var failCompletion = false
    func begin(purpose: AutomationManualPurpose, timeout: Duration) async throws -> AutomationManualRequest {
        #expect(purpose == .libraryMutation)
        if failBegin { throw BackendFailure(code: "automation_blocked", message: "Synthetic busy agent") }
        active = true
        return AutomationManualRequest(ownerPID: getpid(), purpose: purpose)
    }
    func complete(_ request: AutomationManualRequest, at completedAt: Date) throws {
        #expect(active); completions += 1
        if failCompletion { throw BackendFailure(code: "automation_blocked", message: "Synthetic completion failure") }
        active = false
    }
    func abandon() { active = false }
}

private actor CatalogBackend: WallpaperBackend {
    var results: [Result<BackendEvent, BackendFailure>]
    let manual: CatalogManualGate?
    var calls: [[String]] = []
    var holdWrite = false
    var continuation: CheckedContinuation<Void, Never>?
    init(_ results: [Result<BackendEvent, BackendFailure>], manual: CatalogManualGate? = nil, holdWrite: Bool = false) {
        self.results = results; self.manual = manual; self.holdWrite = holdWrite
    }
    func performRequest(_ arguments: [String], expectedCommand: String,
                        progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        calls.append(arguments)
        if expectedCommand == "catalog_upgrade" && !arguments.contains("--dry-run") {
            #expect(await manual?.active == true)
            if holdWrite { await withCheckedContinuation { continuation = $0 } }
        }
        guard !results.isEmpty else { throw BackendFailure(code: "io_error", message: "Synthetic refresh failure") }
        return try results.removeFirst().get()
    }
    func recorded() -> [[String]] { calls }
    func release() { holdWrite = false; continuation?.resume(); continuation = nil }
    func waitForWriter() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while continuation == nil {
            guard ContinuousClock.now < deadline else { throw BackendFailure(code: "test_timeout", message: "Writer did not start") }
            await Task.yield()
        }
    }
}

@Test(arguments: [1, 2]) @MainActor func catalogInspectionKeepsLegacyLibraryAndOtherManagementAvailable(fromVersion: Int) async throws {
    for legacy in [false, true] {
        let backend = CatalogBackend([.success(try catalogList(fromVersion: fromVersion, legacy: legacy))])
        let store = AppStore(client: backend)
        #expect(await store.loadLibrary())
        #expect(store.items.count == 1 && store.backendState == "ready" && store.mayMutate)
        #expect(store.canPrepareVideos && !store.catalogCompatibility.permitsActivation)
        store.queue.append(ImportJob(draft: VideoDraft(url: URL(fileURLWithPath: "/synthetic/input.mov"), duration: 2, width: 2, height: 2), variantID: "pending"))
        #expect(store.runQueue() == nil && !store.operationActive)
        #expect(store.canOpenCatalogUpgrade == !legacy)
        var entered = false
        await store.runExternalOperation { entered = true }?.value
        #expect(entered)
        #expect(await backend.recorded().count == 1)
    }
}

@Test(.timeLimit(.minutes(1)), arguments: [1, 2]) @MainActor func catalogUpgradeDrainsBeforeBarrierCompletionAndDeferredQuit(fromVersion: Int) async throws {
    let manual = CatalogManualGate()
    let backend = CatalogBackend([.success(try catalogList(fromVersion: fromVersion)), .success(try catalogResult(fromVersion: fromVersion)),
        .success(try catalogResult("upgraded", fromVersion: fromVersion)), .success(try catalogList(fromVersion: fromVersion, compatible: true))], manual: manual, holdWrite: true)
    var replies = 0
    let store = AppStore(client: backend, resourceManualSelection: manual, completeDeferredQuit: { replies += 1 })
    #expect(await store.loadLibrary())
    await store.openCatalogUpgrade()?.value
    #expect(store.canConfirmCatalogUpgrade && !manual.active && !store.canConfirmMaintenance)
    #expect(store.catalogUpgradeReport?.fromVersion == UInt64(fromVersion))
    #expect(store.catalogUpgradeReport?.toVersion == UInt64(fromVersion + 1))
    #expect(await backend.recorded() == [BackendArguments.list, BackendArguments.upgradeCatalog(dryRun: true)])
    let write = try #require(store.confirmCatalogUpgrade())
    try await backend.waitForWriter()
    store.requestQuitAfterCurrent(); write.cancel(); store.closeMaintenance()
    #expect(store.maintenancePresented && manual.active && manual.completions == 0 && replies == 0)
    await backend.release(); await write.value
    #expect(store.catalogUpgradeCompleted && store.catalogCompatibility.permitsActivation)
    #expect(store.catalogUpgradeBackupID == "txn-catalog-fixture" && store.maintenanceFailure == nil)
    #expect(manual.completions == 1 && !manual.active && replies == 1)
    #expect(await backend.recorded()[2] == BackendArguments.upgradeCatalog(dryRun: false, planToken: "reviewed-catalog-token"))
}

@Test(arguments: [1, 2]) @MainActor func catalogUpgradePreservesCommitWhenReloadCompletionAndRefreshFail(fromVersion: Int) async throws {
    let manual = CatalogManualGate(); manual.failCompletion = true
    let backend = CatalogBackend([.success(try catalogList(fromVersion: fromVersion)), .success(try catalogResult(fromVersion: fromVersion)),
        .success(try catalogResult("upgraded", fromVersion: fromVersion, warning: true))], manual: manual)
    let store = AppStore(client: backend, resourceManualSelection: manual)
    _ = await store.loadLibrary(); await store.openCatalogUpgrade()?.value; await store.confirmCatalogUpgrade()?.value
    #expect(store.catalogUpgradeCompleted && store.maintenanceFailure == nil)
    #expect(store.catalogUpgradeWarning != nil && store.catalogReloadWarning != nil && store.libraryRefreshFailure != nil)
    #expect(!store.canConfirmCatalogUpgrade && !manual.active)
}

@Test(arguments: [1, 2], [false, true])
@MainActor func catalogUpgradeClearsOnlyResolvedCatalogFailureAndKeepsQueuedWorkPaused(fromVersion: Int, preserveOtherFailure: Bool) async throws {
    let manual = CatalogManualGate()
    let backend = CatalogBackend([.success(try catalogList(fromVersion: fromVersion)), .success(try catalogResult(fromVersion: fromVersion)),
        .success(try catalogResult("upgraded", fromVersion: fromVersion)), .success(try catalogList(fromVersion: fromVersion, compatible: true))], manual: manual)
    let store = AppStore(client: backend, resourceManualSelection: manual)
    store.queue.append(ImportJob(draft: VideoDraft(url: URL(fileURLWithPath: "/synthetic/input.mov"),
        duration: 2, width: 2, height: 2), variantID: "pending"))
    #expect(await store.loadLibrary())
    #expect(store.failure?.code == "catalog_incompatible" && store.queue.paused)
    if preserveOtherFailure { store.failure = BackendFailure(code: "encoding_failed", message: "Synthetic earlier import failure") }
    await store.openCatalogUpgrade()?.value; await store.confirmCatalogUpgrade()?.value
    #expect(store.catalogUpgradeCompleted && store.catalogCompatibility.permitsActivation)
    #expect(store.failure?.code == (preserveOtherFailure ? "encoding_failed" : nil))
    #expect(store.queue.paused && store.queue.pendingCount == 1 && store.runQueue() == nil)
    #expect(await backend.recorded().count == 4)
}

@Test(arguments: [1, 2]) @MainActor func catalogUpgradeBarrierOrCatalogConflictCannotReuseConfirmation(fromVersion: Int) async throws {
    for failBegin in [false, true] {
        let manual = CatalogManualGate(); manual.failBegin = failBegin
        var results: [Result<BackendEvent, BackendFailure>] = [.success(try catalogList(fromVersion: fromVersion)), .success(try catalogResult(fromVersion: fromVersion))]
        if !failBegin { results.append(.failure(BackendFailure(code: "catalog_changed", message: "Synthetic catalog changed"))) }
        results.append(.success(try catalogList(fromVersion: fromVersion)))
        let backend = CatalogBackend(results, manual: manual)
        let store = AppStore(client: backend, resourceManualSelection: manual)
        _ = await store.loadLibrary(); await store.openCatalogUpgrade()?.value; await store.confirmCatalogUpgrade()?.value
        #expect(!store.catalogUpgradeCompleted && store.catalogUpgradeReport == nil && !store.canConfirmCatalogUpgrade)
        #expect(store.maintenanceFailure?.code == (failBegin ? "automation_blocked" : "catalog_changed"))
        #expect(await backend.recorded().count == (failBegin ? 3 : 4))
    }
}

@Test(arguments: [1, 2]) @MainActor func catalogUpgradePreviewAcceptsAnExternalCompletedUpdateWithoutWriting(fromVersion: Int) async throws {
    let backend = CatalogBackend([.success(try catalogList(fromVersion: fromVersion)), .success(try catalogResult("unchanged", fromVersion: fromVersion))])
    let store = AppStore(client: backend)
    _ = await store.loadLibrary(); await store.openCatalogUpgrade()?.value
    #expect(store.catalogUpgradeReport?.changesRequired == false)
    #expect(store.maintenanceFailure == nil && !store.canConfirmCatalogUpgrade)
    #expect(await backend.recorded().count == 2)
}

@Test(arguments: [1, 2]) @MainActor func catalogUpgradeReviewFitsItsWindowWithoutStartingWork(fromVersion: Int) async throws {
    LayoutTestSupport.prepareApplication()
    let backend = CatalogBackend([])
    let store = AppStore(client: backend)
    store.maintenancePresented = true; store.maintenanceCatalog = true
    store.catalogUpgradeReport = try catalogResult(fromVersion: fromVersion).catalogUpgradeReport
    let (host, window) = LayoutTestSupport.mount(CatalogUpgradeView(store: store)
        .background(Color(nsColor: .windowBackgroundColor)), size: CGSize(width: 580, height: 440))
    defer { LayoutTestSupport.unmount(window) }
    for _ in 0..<3 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
    #expect(host.fittingSize.width <= 581 && host.fittingSize.height <= 441)
    #expect(await backend.recorded().isEmpty)
    try LayoutTestSupport.snapshot(host, name: "catalog-upgrade-review-\(fromVersion)-to-\(fromVersion + 1)")
}
