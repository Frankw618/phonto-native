import AppKit
import SwiftUI
import Testing
@testable import PhontoCore
@testable import PhontoManager

private func resourceTestResult(_ status: String = "planned", blocked: Bool = false, unavailable: Bool = false,
                                reloadWarning: String? = nil) throws -> BackendEvent {
    var items: [[String: Any]] = [
        ["id": "one", "name": "Synthetic wallpaper", "action": blocked ? "blocked" : "protect", "bytes": blocked ? 0 : 1_000,
         "reason": blocked ? "The synthetic resource changed after it was recorded." : ""],
        ["id": "two", "name": "Synthetic missing wallpaper", "action": unavailable ? "unavailable" : "repair", "bytes": unavailable ? 0 : 2_000]
    ]
    if !blocked { items[0].removeValue(forKey: "reason") }
    var object: [String: Any] = [
        "version": 1, "type": "result", "command": "resources", "status": status,
        "report": ["plan_token": "resource-token", "protect_count": blocked ? 0 : 1, "repair_count": unavailable ? 0 : 1,
                   "unavailable_count": unavailable ? 1 : 0, "blocked_count": blocked ? 1 : 0,
                   "durable_bytes": 3_000, "completed_count": status == "completed" ? (blocked ? 0 : 1) + (unavailable ? 0 : 1) : status == "partial" ? 1 : 0,
                   "failure": status == "partial" ? ("A later synthetic wallpaper changed." as Any) : NSNull(), "items": items]
    ]
    if let reloadWarning { object["reload_warning"] = reloadWarning }
    return try BackendEvent.decode(JSONSerialization.data(withJSONObject: object))
}

private func resourceTestListing() throws -> BackendEvent {
    try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"list","backend_state":"ready","capabilities":{"resource_maintenance_v1":true},"items":[{"id":"one","name":"Synthetic wallpaper","resource_state":"ready","selection":"not_selected","can_delete":true,"protection_state":"protected","durable_bytes":1000},{"id":"two","name":"Synthetic missing wallpaper","resource_state":"ready","selection":"not_selected","can_delete":true,"protection_state":"protected","durable_bytes":2000}]}"#.utf8))
}

private actor ResourceTestGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false
    func wait() async { if !opened { await withCheckedContinuation { continuation = $0 } } }
    func release() { opened = true; continuation?.resume(); continuation = nil }
}

@MainActor private final class ResourceTestManualGate: AutomationManualSelectionManaging {
    private(set) var active = false
    private(set) var begins = 0
    private(set) var completions = 0
    private(set) var abandons = 0
    var beginFailure: BackendFailure?
    var completionFailure: BackendFailure?
    private var request: AutomationManualRequest?

    func begin(purpose: AutomationManualPurpose, timeout: Duration) async throws -> AutomationManualRequest {
        #expect(purpose == .libraryMutation && !active)
        begins += 1
        if let beginFailure { throw beginFailure }
        active = true
        let request = AutomationManualRequest(ownerPID: getpid(), purpose: purpose)
        self.request = request
        return request
    }
    func complete(_ request: AutomationManualRequest, at completedAt: Date) throws {
        #expect(active && self.request == request)
        completions += 1
        if let completionFailure { throw completionFailure }
        active = false; self.request = nil
    }
    func abandon() { active = false; request = nil; abandons += 1 }
}

private actor ResourceTestBackend: WallpaperBackend {
    private var results: [Result<BackendEvent, BackendFailure>]
    private let writeGate: ResourceTestGate?
    private let manualGate: ResourceTestManualGate?
    private(set) var writerObservedManualActive: Bool?
    private var calls: [[String]] = []
    init(_ results: [Result<BackendEvent, BackendFailure>], writeGate: ResourceTestGate? = nil,
         manualGate: ResourceTestManualGate? = nil) {
        self.results = results; self.writeGate = writeGate; self.manualGate = manualGate
    }
    func performRequest(_ arguments: [String], expectedCommand: String, progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        calls.append(arguments)
        if expectedCommand == "resources" && !arguments.contains("--dry-run") {
            writerObservedManualActive = await manualGate?.active
            await writeGate?.wait()
        }
        guard !results.isEmpty else { throw BackendFailure(code: "io_error", message: "Synthetic list could not refresh") }
        return try results.removeFirst().get()
    }
    func recorded() -> [[String]] { calls }
}

@Test(.timeLimit(.minutes(1))) @MainActor func resourceReviewUsesTheReviewedTokenAndDrainsItsWriteBeforeQuitting() async throws {
    let gate = ResourceTestGate()
    let manual = ResourceTestManualGate()
    let backend = ResourceTestBackend([.success(try resourceTestResult()), .success(try resourceTestResult("completed")),
                                      .success(try resourceTestListing())], writeGate: gate, manualGate: manual)
    var quitReplies = 0
    let store = AppStore(client: backend, resourceManualSelection: manual, completeDeferredQuit: { quitReplies += 1 })
    store.items = try #require(resourceTestListing().items)
    store.supportsResourceMaintenance = true
    await store.openResourceMaintenance(ids: ["one", "two"])?.value
    #expect(manual.begins == 0 && !manual.active)
    #expect(store.canConfirmResourceMaintenance && !store.canConfirmMaintenance)
    #expect(!store.canPrepareVideos && !store.mayMutate && store.refresh() == nil && store.runQueue() == nil)
    let write = store.confirmResourceMaintenance()
    #expect(write != nil && store.operationActive && store.maintenanceBusy)
    #expect(store.confirmResourceMaintenance() == nil && store.previewResourceMaintenance() == nil)
    store.closeMaintenance()
    #expect(store.maintenancePresented)
    store.requestQuitAfterCurrent()
    while await backend.recorded().count < 2 { await Task.yield() }
    write?.cancel()
    #expect(manual.active && manual.completions == 0)
    #expect(quitReplies == 0)
    await gate.release(); await write?.value
    #expect(quitReplies == 1 && store.resourceMaintenanceCompleted)
    #expect(manual.completions == 1 && !manual.active && manual.abandons == 0)
    #expect(await backend.writerObservedManualActive == true)
    #expect(store.maintenanceFailure == nil && store.libraryRefreshFailure == nil)
    let calls = await backend.recorded()
    try #require(calls.count == 3)
    #expect(calls[0] == ["maintain-lockscreen-resources", "one", "two", "--dry-run", "--json"])
    #expect(calls[1] == ["maintain-lockscreen-resources", "one", "two", "--plan-token", "resource-token", "--json"])
    #expect(calls[2] == BackendArguments.list)
}

@Test @MainActor func committedResourceRestoreRemainsSuccessfulWhenRefreshFails() async throws {
    let backend = ResourceTestBackend([.success(try resourceTestResult()), .success(try resourceTestResult("completed"))])
    let store = AppStore(client: backend, resourceManualSelection: ResourceTestManualGate())
    store.items = try #require(resourceTestListing().items); store.supportsResourceMaintenance = true
    await store.openResourceMaintenance()?.value
    await store.confirmResourceMaintenance()?.value
    #expect(store.resourceMaintenanceCompleted && store.maintenanceFailure == nil)
    #expect(store.notice == L10n.text("resources.completed"))
    #expect(store.libraryRefreshFailure?.code == "library_refresh_failed")
    #expect(!store.canConfirmResourceMaintenance && !store.mayMutate)
}

@Test @MainActor func resourceReviewRejectsBlockersAndInvalidatesFailedConfirmation() async throws {
    let blocked = ResourceTestBackend([.success(try resourceTestResult(blocked: true))])
    let blockedStore = AppStore(client: blocked, resourceManualSelection: ResourceTestManualGate())
    blockedStore.items = try #require(resourceTestListing().items); blockedStore.supportsResourceMaintenance = true
    await blockedStore.openResourceMaintenance()?.value
    #expect(!blockedStore.canConfirmResourceMaintenance && blockedStore.confirmResourceMaintenance() == nil)
    #expect(await blocked.recorded().count == 1)

    let conflict = ResourceTestBackend([.success(try resourceTestResult(unavailable: true)),
        .failure(BackendFailure(code: "catalog_changed", message: "Synthetic plan changed")), .success(try resourceTestListing())])
    let store = AppStore(client: conflict, resourceManualSelection: ResourceTestManualGate())
    store.items = try #require(resourceTestListing().items); store.supportsResourceMaintenance = true
    await store.openResourceMaintenance()?.value
    #expect(store.canConfirmResourceMaintenance)
    await store.confirmResourceMaintenance()?.value
    #expect(store.resourceMaintenanceReport == nil && !store.canConfirmResourceMaintenance)
    #expect(store.maintenanceFailure?.code == "catalog_changed" && !store.resourceMaintenanceCompleted)
}

@Test @MainActor func libraryReadNeverStartsResourceProtectionAndOlderHelpersStayCompatible() async throws {
    let backend = ResourceTestBackend([.success(try resourceTestListing())])
    let store = AppStore(client: backend, resourceManualSelection: ResourceTestManualGate())
    #expect(store.openResourceMaintenance() == nil)
    await store.refresh()?.value
    #expect(store.supportsResourceMaintenance && !store.maintenancePresented)
    #expect(await backend.recorded() == [BackendArguments.list])
}

@Test @MainActor func resourceRecoverySheetFitsTheNativeReviewWindow() async throws {
    LayoutTestSupport.prepareApplication()
    let backend = ResourceTestBackend([])
    let store = AppStore(client: backend, resourceManualSelection: ResourceTestManualGate())
    store.maintenancePresented = true; store.maintenanceResources = true
    store.resourceMaintenanceReport = try resourceTestResult(blocked: true, unavailable: true).resourceReport
    let (host, window) = LayoutTestSupport.mount(ResourceMaintenanceView(store: store)
        .background(Color(nsColor: .windowBackgroundColor)), size: CGSize(width: 560, height: 510))
    defer { LayoutTestSupport.unmount(window) }
    for _ in 0..<3 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
    #expect(host.fittingSize.width <= 561 && host.fittingSize.height <= 511)
    #expect(await backend.recorded().isEmpty)
    try LayoutTestSupport.snapshot(host, name: "resource-maintenance-review")
}

@Test @MainActor func resourceStorageTotalsAndDeletionIncludeTheRecoveryCopy() throws {
    let item = try JSONDecoder().decode(WallpaperItem.self, from: Data(#"{"id":"one","name":"Synthetic wallpaper","resource_state":"ready","selection":"not_selected","can_delete":true,"storage":{"video_bytes":600,"thumbnail_bytes":400,"reclaimable_bytes":1000},"protection_state":"protected","durable_bytes":3000}"#.utf8))
    #expect(item.totalManagedBytes == 4_000 && item.totalReclaimableBytes == 4_000)
    let message = item.deletionConfirmationMessage
    for bytes in [UInt64(1_000), 3_000, 4_000] { #expect(message.contains(ManagedStorage.format(bytes))) }
    #expect(message.contains(item.name))
}

@Test @MainActor func resourceManualBarrierFailurePreventsAnyWriter() async throws {
    let manual = ResourceTestManualGate()
    manual.beginFailure = BackendFailure(code: "automation_blocked", message: "Synthetic writer did not drain")
    let backend = ResourceTestBackend([.success(try resourceTestResult()), .success(try resourceTestListing())])
    let store = AppStore(client: backend, resourceManualSelection: manual)
    store.items = try #require(resourceTestListing().items); store.supportsResourceMaintenance = true
    await store.openResourceMaintenance()?.value
    await store.confirmResourceMaintenance()?.value
    #expect(manual.begins == 1 && manual.completions == 0 && !manual.active)
    #expect(store.maintenanceFailure?.code == "automation_blocked" && !store.resourceMaintenanceCompleted)
    let calls = await backend.recorded()
    #expect(calls.count == 2 && calls[0].contains("--dry-run") && calls[1] == BackendArguments.list)
}

@Test @MainActor func resourceManualCompletionFailureDoesNotRelabelACommittedRestore() async throws {
    let manual = ResourceTestManualGate()
    manual.completionFailure = BackendFailure(code: "automation_blocked", message: "Synthetic completion could not be saved")
    let backend = ResourceTestBackend([.success(try resourceTestResult()), .success(try resourceTestResult("completed")),
                                      .success(try resourceTestListing())], manualGate: manual)
    let store = AppStore(client: backend, resourceManualSelection: manual)
    store.items = try #require(resourceTestListing().items); store.supportsResourceMaintenance = true
    await store.openResourceMaintenance()?.value
    await store.confirmResourceMaintenance()?.value
    #expect(store.resourceMaintenanceCompleted && store.maintenanceFailure == nil)
    #expect(store.resourceMaintenanceWarning?.code == "automation_blocked")
    #expect(store.notice == L10n.text("resources.completed"))
    #expect(manual.completions == 1 && manual.abandons == 1 && !manual.active)
}

@Test @MainActor func resourcePartialCommitRemainsVisibleAndNeedsANewReview() async throws {
    let manual = ResourceTestManualGate()
    let backend = ResourceTestBackend([.success(try resourceTestResult()), .success(try resourceTestResult("partial")),
                                      .success(try resourceTestListing())], manualGate: manual)
    let store = AppStore(client: backend, resourceManualSelection: manual)
    store.items = try #require(resourceTestListing().items); store.supportsResourceMaintenance = true
    await store.openResourceMaintenance()?.value
    await store.confirmResourceMaintenance()?.value
    #expect(store.resourceMaintenanceCompleted && store.resourceMaintenancePartial)
    #expect(store.maintenanceFailure == nil && store.resourceMaintenanceReport?.completedCount == 1)
    #expect(store.resourceMaintenanceReport?.failure != nil)
    #expect(!store.canConfirmResourceMaintenance && store.confirmResourceMaintenance() == nil)
    #expect(store.notice == L10n.format("resources.partial", 1, 2))
    #expect(manual.completions == 1 && !manual.active)
    #expect(await backend.recorded().count == 3)
}

@Test(.timeLimit(.minutes(1))) @MainActor func resourceNativeMenuReviewsOnlyTheChosenWallpaper() async throws {
    LayoutTestSupport.prepareApplication()
    let plan = try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"resources","status":"planned","report":{"plan_token":"scoped-token","protect_count":0,"repair_count":1,"unavailable_count":0,"blocked_count":0,"durable_bytes":1000,"completed_count":0,"failure":null,"items":[{"id":"one","name":"Repairable wallpaper","action":"repair","bytes":1000,"reason":null}]}}"#.utf8))
    let backend = ResourceTestBackend([.success(plan)])
    let store = AppStore(client: backend, resourceManualSelection: ResourceTestManualGate())
    store.items = try JSONDecoder().decode([WallpaperItem].self, from: Data(#"[{"id":"one","name":"Repairable wallpaper","resource_state":"missing","video_path":"/synthetic/one.mov","selection":"not_selected","can_delete":true,"protection_state":"protected","can_repair":true,"durable_bytes":1000},{"id":"two","name":"Unrelated changed copy","resource_state":"ready","selection":"not_selected","can_delete":false,"protection_state":"unsafe"}]"#.utf8))
    store.supportsResourceMaintenance = true
    let (host, window) = LayoutTestSupport.mount(NativeWallpaperLibrary(store: store, mode: .grid),
        size: CGSize(width: 800, height: 420))
    defer { LayoutTestSupport.unmount(window) }
    for _ in 0..<4 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
    func collection(in view: NSView) -> NSCollectionView? {
        if let value = view as? NSCollectionView { return value }
        return view.subviews.lazy.compactMap { collection(in: $0) }.first
    }
    let collection = try #require(collection(in: host))
    let item = try #require(collection.item(at: IndexPath(item: 0, section: 0)) as? NativeWallpaperItem)
    let menuItem = try #require(item.view.menu?.items.first { $0.tag == NativeWallpaperAction.resources.rawValue })
    #expect(menuItem.isEnabled)
    let action = try #require(menuItem.action)
    NSApp.sendAction(action, to: menuItem.target, from: menuItem)
    while store.maintenanceBusy { await Task.yield() }
    #expect(store.resourceMaintenanceIDs == ["one"] && store.canConfirmResourceMaintenance)
    #expect(await backend.recorded() == [["maintain-lockscreen-resources", "one", "--dry-run", "--json"]])
}

@Test @MainActor func resourceReloadWarningsPreserveCompletedAndPartialTruthAlongsideBarrierWarnings() async throws {
    for (status, completionFails) in [("completed", false), ("completed", true), ("partial", false)] {
        let warning = "Synthetic player reload could not complete."
        let manual = ResourceTestManualGate()
        if completionFails { manual.completionFailure = BackendFailure(code: "automation_blocked", message: "Synthetic barrier completion failed") }
        let backend = ResourceTestBackend([.success(try resourceTestResult()),
            .success(try resourceTestResult(status, reloadWarning: warning)), .success(try resourceTestListing())], manualGate: manual)
        let store = AppStore(client: backend, resourceManualSelection: manual)
        store.items = try #require(resourceTestListing().items); store.supportsResourceMaintenance = true
        await store.openResourceMaintenance()?.value
        await store.confirmResourceMaintenance()?.value
        #expect(store.resourceMaintenanceCompleted && store.maintenanceFailure == nil)
        #expect(store.resourceMaintenancePartial == (status == "partial"))
        #expect(store.resourcePlaybackReloadWarning == warning)
        #expect((store.resourceMaintenanceWarning != nil) == completionFails)
        #expect(store.notice == (status == "partial" ? L10n.format("resources.partial", 1, 2) : L10n.text("resources.completed")))
        #expect(!store.canConfirmResourceMaintenance && !manual.active)
        store.closeMaintenance()
        #expect(store.resourcePlaybackReloadWarning == nil && store.resourceMaintenanceWarning == nil)
    }
}
