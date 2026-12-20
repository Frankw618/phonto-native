import AppKit
import SwiftUI
import Testing
@testable import PhontoCore
@testable import PhontoManager

private func maintenanceResult(_ status: String, blockers: [String] = [], command: String = "cleanup", pending: Bool = false) throws -> BackendEvent {
    let report: [String: Any] = ["managed_count": 31, "managed_bytes": 2_472_000_000,
        "backup_bytes": 9_841_000_000, "legacy_bytes": 339_500_000, "reclaimable_bytes": 9_800_000_000,
        "retained_bytes": 41_000_000, "cleanup_pending": pending, "plan_token": "review-token", "blockers": blockers,
        "items": (0..<24).map { ["id": "backup/fixture-\($0)", "kind": "backup", "bytes": 410_000_000,
                                "disposition": "remove", "reason": "Synthetic backup description that remains readable inside the scrolling details area."] as [String: Any] }]
    return try BackendEvent.decode(JSONSerialization.data(withJSONObject: ["version": 1, "type": "result", "command": command, "status": status, "report": report]))
}

private actor MaintenanceGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var open = false
    func wait() async { if !open { await withCheckedContinuation { continuation = $0 } } }
    func release() { open = true; continuation?.resume(); continuation = nil }
}

private actor MaintenanceBackend: WallpaperBackend {
    private var events: [BackendEvent]
    private var calls: [[String]] = []
    private let gate: MaintenanceGate?
    init(events: [BackendEvent], gate: MaintenanceGate? = nil) { self.events = events; self.gate = gate }
    func performRequest(_ arguments: [String], expectedCommand: String, progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        calls.append(arguments)
        if calls.count == 2 { await gate?.wait() }
        guard !events.isEmpty else { throw BackendFailure(code: "internal_error", message: "Unexpected fixture call") }
        return events.removeFirst()
    }
    func recorded() -> [[String]] { calls }
}

@Test(.timeLimit(.minutes(1))) @MainActor func maintenanceReviewBlocksNewWorkAndCleansSafeSubsetWithTheReviewedToken() async throws {
    let gate = MaintenanceGate()
    let listing = try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"list","items":[],"backend_state":"ready"}"#.utf8))
    let backend = MaintenanceBackend(events: [try maintenanceResult("planned", blockers: ["A synthetic backup must be retained"]),
                                               try maintenanceResult("partial", blockers: ["A synthetic backup must be retained"], pending: true), listing], gate: gate)
    let store = AppStore(client: backend)
    store.maintenancePresented = true
    await store.previewMaintenance()?.value
    #expect(store.canConfirmMaintenance)
    #expect(!store.canPrepareVideos && !store.mayMutate && store.refresh() == nil && store.runQueue() == nil)
    let task = store.confirmMaintenance()
    while await backend.recorded().count < 2 { await Task.yield() }
    #expect(store.maintenanceBusy && store.operationActive)
    let delegate = PhontoAppDelegate(); delegate.store = store
    #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
    store.closeMaintenance()
    #expect(store.maintenancePresented)
    await gate.release(); await task?.value
    #expect(!store.maintenanceBusy && !store.operationActive && store.queue.paused)
    let calls = await backend.recorded()
    #expect(calls[1] == ["cleanup-lockscreen-backups", "--plan-token", "review-token", "--json"])
    store.maintenanceUninstall = true
    #expect(!store.canConfirmMaintenance)
    store.closeMaintenance()
    #expect(!store.maintenancePresented)
}

@Test @MainActor func cleanupPendingKeepsSuccessfulOperationNoticeAndGatesMaintenanceRecovery() throws {
    let store = AppStore(client: MaintenanceBackend(events: []))
    let result = try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"remove","status":"removed","asset_id":"fixture","cleanup":{"pending":true,"detail":"fixture cleanup failure"}}"#.utf8))
    store.recordCleanup(result)
    #expect(store.notice == L10n.text("maintenance.cleanup_pending") && store.queue.paused)
    store.backendState = "maintenance_required"
    #expect(!store.mayMutate && !store.canPrepareVideos && store.canOpenMaintenance)
    store.isPreparing = true
    #expect(!store.canOpenMaintenance)
    store.isPreparing = false; store.isReading = true
    #expect(!store.canOpenMaintenance)
}

@Test @MainActor func uninstallReviewRequiresActualBackgroundServiceRemoval() async throws {
    var status = AutomationServiceStatus.enabled
    var stopCount = 0
    let backend = MaintenanceBackend(events: [
        try maintenanceResult("planned", command: "uninstall"),
        try maintenanceResult("planned", command: "uninstall")
    ])
    let store = AppStore(client: backend, locationProbeStatus: { .notRegistered },
                         locationProbeHasRetainedState: { false }, automationStatus: { status }, stopAutomation: {
        stopCount += 1; status = .notRegistered
    })
    store.maintenancePresented = true; store.maintenanceUninstall = true
    await store.previewMaintenance(recover: true)?.value
    #expect(store.maintenanceAutomationNeedsStop && !store.canConfirmMaintenance)
    await store.stopAutomationForMaintenance()?.value
    #expect(stopCount == 1 && !store.maintenanceAutomationNeedsStop && store.canConfirmMaintenance)
    #expect(await backend.recorded().allSatisfy { $0.contains("--dry-run") })
}

@MainActor private final class MaintenanceFrame { var value = CGRect.zero }

@Test(.timeLimit(.minutes(1))) @MainActor func maintenanceReviewFitsRealWindowsWithExpandedLongDetails() async throws {
    LayoutTestSupport.prepareApplication()
    for uninstall in [false, true] {
        for height: CGFloat in [580, 760] {
            let store = AppStore(client: MaintenanceBackend(events: []))
            store.maintenancePresented = true; store.maintenanceUninstall = uninstall
            if uninstall {
                let path = "/Applications/Phonto.app"
                let tree = UninstallTreeSnapshot(path: path, entries: [UninstallFileRecord(relativePath: "", device: 1, inode: 1, directory: true, digest: nil)])
                store.maintenanceApp = UninstallAppSnapshot(path: path, device: 1, inode: 1, digest: "synthetic", bytes: 24_000_000, tree: tree)
            }
            store.maintenanceReport = try maintenanceResult("planned", blockers: [String(repeating: "Synthetic preservation reason. ", count: 30)], command: uninstall ? "uninstall" : "cleanup").report
            let frame = MaintenanceFrame()
            let (host, window) = LayoutTestSupport.mount(ZStack {
                MaintenanceView(store: store, detailsExpanded: true)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("maintenance-viewport")) } action: { frame.value = $0 }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(nsColor: .windowBackgroundColor))
                .coordinateSpace(name: "maintenance-viewport"), size: CGSize(width: 860, height: height))
            defer { LayoutTestSupport.unmount(window) }
            for _ in 0..<12 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
            #expect(frame.value.width == 600 && frame.value.height == 520)
            #expect(frame.value.minY >= 0 && frame.value.maxY <= height)
            try LayoutTestSupport.snapshot(host, name: "maintenance-\(uninstall ? "uninstall" : "cleanup")-\(Int(height))")
        }
    }
}

@Test @MainActor func uninstallWaitsForExplicitLocationProbeCleanup() async throws {
    var probe = AutomationServiceStatus.enabled
    var finishes = 0
    let backend = MaintenanceBackend(events: [
        try maintenanceResult("planned", command: "uninstall"),
        try maintenanceResult("planned", command: "uninstall")
    ])
    let store = AppStore(client: backend, locationProbeStatus: { probe }, locationProbeHasRetainedState: { false }, finishLocationProbe: {
        finishes += 1; probe = .notRegistered
    }, automationStatus: { .notRegistered })
    store.maintenancePresented = true; store.maintenanceUninstall = true
    await store.previewMaintenance(recover: true)?.value
    #expect(store.maintenanceProbeNeedsStop && !store.canConfirmMaintenance)
    await store.finishLocationProbeForMaintenance()?.value
    #expect(finishes == 1 && !store.maintenanceProbeNeedsStop && store.canConfirmMaintenance)
}

@Test @MainActor func emptyDirectoryCleanupCanBeConfirmedWithoutReclaimableBytes() throws {
    let app = AppStore()
    let report: [String: Any] = ["plan_token": "test", "managed_count": 0, "managed_bytes": 0,
        "backup_bytes": 0, "legacy_bytes": 0, "reclaimable_bytes": 0, "retained_bytes": 0,
        "items": [["id": "txn-empty", "kind": "cleanup", "bytes": 0, "disposition": "remove"]],
        "blockers": [], "cleanup_pending": true]
    let data = try JSONSerialization.data(withJSONObject: report)
    app.maintenancePresented = true
    app.maintenanceReport = try JSONDecoder().decode(MaintenanceReport.self, from: data)
    #expect(app.canConfirmMaintenance)
}
