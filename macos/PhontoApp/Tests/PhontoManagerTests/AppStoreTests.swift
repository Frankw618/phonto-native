import AppKit
import Foundation
import Testing
import PhontoCore
@testable import PhontoManager

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

private actor ScriptedBackend: WallpaperBackend {
    struct Step: Sendable {
        let command: String
        let result: Result<BackendEvent, BackendFailure>
        var gate: AsyncGate? = nil
    }
    private var steps: [Step]
    private var calls: [[String]] = []
    private var observers: [(Int, CheckedContinuation<Void, Never>)] = []
    private var progressObservers: [@Sendable (BackendEvent) async -> Void] = []
    init(_ steps: [Step]) { self.steps = steps }
    func performRequest(_ arguments: [String], expectedCommand: String,
             progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        calls.append(arguments)
        progressObservers.append(progress)
        for (_, observer) in observers.filter({ $0.0 <= calls.count }) { observer.resume() }
        observers.removeAll { $0.0 <= calls.count }
        guard !steps.isEmpty else { throw BackendFailure(code: "internal_error", message: "Unexpected backend call") }
        let step = steps.removeFirst()
        guard step.command == expectedCommand else {
            throw BackendFailure(code: "internal_error", message: "Expected \(step.command), received \(expectedCommand)")
        }
        await step.gate?.wait()
        return try step.result.get()
    }
    func waitForCalls(_ count: Int) async {
        if calls.count >= count { return }
        await withCheckedContinuation { observers.append((count, $0)) }
    }
    func recordedCalls() -> [[String]] { calls }
    func emitProgress(call: Int, fraction: Double) async throws {
        try await progressObservers[call](event(["version": 1, "type": "progress", "stage": "analyzing", "fraction": fraction]))
    }
}

private func event(_ object: [String: Any]) throws -> BackendEvent {
    try BackendEvent.decode(JSONSerialization.data(withJSONObject: object))
}

private func item(_ id: String, name: String? = nil, selection: String = "not_selected", canRename: Bool? = true) throws -> WallpaperItem {
    var value: [String: Any] = ["id": id, "name": name ?? id, "thumbnail_path": NSNull(),
                               "video_path": "/tmp/managed-only-\(id).mov", "resource_state": "ready",
                               "selection": selection, "can_delete": selection == "not_selected", "delete_block_reason": NSNull()]
    if let canRename { value["can_rename"] = canRename }
    return try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: value))
}

private func listing(_ items: [WallpaperItem]) throws -> BackendEvent {
    let encoded = try JSONEncoder().encode(items)
    return try event(["version": 1, "type": "result", "command": "list", "backend_state": "ready",
                      "items": JSONSerialization.jsonObject(with: encoded), "backup_id": NSNull(),
                      "catalog_compatibility": ["state": "compatible", "local_version": 2, "system_version": 2, "can_upgrade": false]])
}

private func install(_ id: String, status: String = "imported") throws -> BackendEvent {
    try event(["version": 1, "type": "result", "command": "install", "status": status,
               "asset_id": id, "backup_id": NSNull()])
}

private func job(_ id: String) -> ImportJob {
    ImportJob(draft: VideoDraft(url: URL(fileURLWithPath: "/tmp/nonexistent-original-\(id).mov"), duration: 6, width: 1920, height: 1080), variantID: id)
}

@Test(.timeLimit(.minutes(1)), arguments: ["resume", "paused", "quit"])
@MainActor func externalOperationDrainsBeforeResumingOnlyEligibleQueuedWork(mode: String) async throws {
    let gate = AsyncGate()
    let backend = ScriptedBackend(mode == "resume" ? [
        .init(command: "install", result: .success(try install("waiting"))),
        .init(command: "list", result: .success(try listing([])))
    ] : [])
    var replies = 0, entered = false
    let store = catalogReadyFixture(AppStore(client: backend, completeDeferredQuit: { replies += 1 }))
    store.queue.append(job("waiting"))
    store.queue.paused = mode == "paused"
    let operation = try #require(store.runExternalOperation {
        entered = true
        await gate.wait()
        #expect(store.operationActive)
    })
    // Admission is synchronous, before the task can start or another model can enter.
    #expect(store.operationActive && store.runExternalOperation({}) == nil && store.runQueue() == nil)
    while !entered { await Task.yield() }
    operation.cancel()
    if mode == "quit" { store.requestQuitAfterCurrent() }
    await Task.yield()
    let beforeRelease = await backend.recordedCalls()
    #expect(store.operationActive && replies == 0 && beforeRelease.isEmpty)
    await gate.release()
    await operation.value
    let completedCalls = await backend.recordedCalls()
    #expect(!store.operationActive)
    switch mode {
    case "resume":
        #expect(store.queue.jobs[0].status == .imported && completedCalls.count == 2)
    case "paused":
        #expect(store.queue.paused && store.queue.jobs[0].status == .waiting && completedCalls.isEmpty)
    default:
        #expect(store.queue.jobs[0].status == .cancelled && replies == 1 && completedCalls.isEmpty)
        store.finishDeferredQuit(); #expect(replies == 1)
    }
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func quittingBatchPreparationDrainsCurrentProbeAndStartsNoLaterProbe(confirming: Bool) async throws {
    let gate = AsyncGate()
    let files = (0..<3).map { URL(fileURLWithPath: "/tmp/synthetic-batch-\($0).mov") }
    let result = try event([
        "version": 1, "type": "result", "command": "probe", "input_path": files[0].path,
        "duration_seconds": 6.0, "track_start_seconds": 0.0, "display_width": 32, "display_height": 32,
        "source_id": "source", "variant_id": "variant", "exists": false
    ])
    let metadata = ScriptedBackend([.init(command: "probe", result: .success(result), gate: gate)])
    let writes = ScriptedBackend([])
    var quitReplies = 0
    let store = catalogReadyFixture(AppStore(client: writes, preparation: VideoPreparationService(backend: metadata),
        completeDeferredQuit: { quitReplies += 1 }))
    let task: Task<Void, Never>?
    if confirming {
        store.drafts = files.map { VideoDraft(url: $0, duration: 6, width: 32, height: 32) }
        store.editorPresented = true
        task = store.confirmDrafts()
    } else { task = store.prepare(files) }
    let operation = try #require(task)
    await metadata.waitForCalls(1)
    store.requestQuitAfterCurrent()
    #expect(store.quitPending && store.isPreparing && quitReplies == 0)
    await gate.release()
    await operation.value
    #expect(await metadata.recordedCalls().count == 1)
    #expect(await writes.recordedCalls().isEmpty)
    #expect(store.queue.jobs.isEmpty && !store.isPreparing && quitReplies == 1)
    if !confirming { #expect(!store.editorPresented && store.drafts.isEmpty) }
    store.finishDeferredQuit(); store.finishDeferredQuit()
    #expect(quitReplies == 1)
}

@Test @MainActor func quittingBeforePreparationTaskRunsStartsNoProbe() async throws {
    let backend = ScriptedBackend([])
    var quitReplies = 0
    let store = catalogReadyFixture(AppStore(client: backend, completeDeferredQuit: { quitReplies += 1 }))
    let task = try #require(store.prepare([URL(fileURLWithPath: "/tmp/synthetic-unstarted.mov")]))
    store.requestQuitAfterCurrent()
    await task.value
    #expect(await backend.recordedCalls().isEmpty)
    #expect(!store.isPreparing && !store.editorPresented && quitReplies == 1)
}

@Test(.timeLimit(.minutes(1))) @MainActor func publishesFirstImportBeforeStartingSecondAndRefreshesSkippedResult() async throws {
    let first = try item("first"), second = try item("second")
    let gate = AsyncGate()
    let backend = ScriptedBackend([
        .init(command: "install", result: .success(try install("first"))),
        .init(command: "list", result: .success(try listing([first]))),
        .init(command: "install", result: .success(try install("second", status: "skipped")), gate: gate),
        .init(command: "list", result: .success(try listing([first, second])))
    ])
    let store = catalogReadyFixture(AppStore(client: backend))
    store.queue.append(job("first")); store.queue.append(job("second"))
    let task = store.runQueue()
    await backend.waitForCalls(3)
    #expect(store.items.map(\.id) == ["first"])
    #expect(store.queue.jobs[0].status == .imported)
    #expect(store.operationActive)
    #expect(!store.mayMutate)
    await gate.release()
    await task?.value
    #expect(store.items.map(\.id) == ["first", "second"])
    #expect(store.queue.jobs[1].status == .skipped)
    #expect(await backend.recordedCalls().map { $0[0] } == ["install-live-lockscreen", "list-lockscreen-wallpapers", "install-live-lockscreen", "list-lockscreen-wallpapers"])
}

@Test(.timeLimit(.minutes(1))) @MainActor func failedRefreshPreservesSuccessAndRetryOnlyRunsPendingImport() async throws {
    let baseline = try item("existing"), first = try item("first"), second = try item("second")
    let backend = ScriptedBackend([
        .init(command: "install", result: .success(try install("first"))),
        .init(command: "list", result: .failure(BackendFailure(code: "io_error", message: "fixture read failure"))),
        .init(command: "list", result: .success(try listing([baseline, first]))),
        .init(command: "install", result: .success(try install("second"))),
        .init(command: "list", result: .success(try listing([baseline, first, second])))
    ])
    let store = catalogReadyFixture(AppStore(client: backend))
    store.items = [baseline]
    store.queue.append(job("first")); store.queue.append(job("second"))
    await store.runQueue()?.value
    #expect(store.items == [baseline])
    #expect(store.queue.jobs[0].status == .imported)
    #expect(store.queue.jobs[1].status == .waiting)
    #expect(store.queue.paused)
    #expect(store.failure == nil)
    #expect(store.libraryRefreshFailure?.code == "library_refresh_failed")
    // The refresh error itself gates mutation, even if another UI state was ready.
    store.backendState = "ready"
    #expect(!store.mayMutate)
    #expect(store.runQueue() == nil)
    await store.resumeQueue()?.value
    #expect(store.libraryRefreshFailure == nil)
    #expect(store.items.map(\.id) == ["existing", "first", "second"])
    #expect(store.queue.jobs.allSatisfy { $0.status == .imported })
    let calls = await backend.recordedCalls()
    #expect(calls.map { $0[0] } == ["install-live-lockscreen", "list-lockscreen-wallpapers", "list-lockscreen-wallpapers", "install-live-lockscreen", "list-lockscreen-wallpapers"])
    #expect(calls.filter { $0[0] == "install-live-lockscreen" && $0[1].contains("original-first") }.count == 1)
    #expect(calls.filter { $0[0] == "install-live-lockscreen" && $0[1].contains("original-second") }.count == 1)
}

@Test(.timeLimit(.minutes(1))) @MainActor func selectedWallpaperCanRenameByIDWithoutSourceAndRefreshesName() async throws {
    let old = try item("managed", name: "现有名称", selection: "selected")
    let newName = "新名 ' \" -- 中文"
    let renamed = try item("managed", name: newName, selection: "selected")
    let backend = ScriptedBackend([
        .init(command: "rename", result: .success(try event(["version": 1, "type": "result", "command": "rename", "status": "renamed", "asset_id": "managed", "backup_id": NSNull()]))),
        .init(command: "list", result: .success(try listing([renamed])))
    ])
    let store = catalogReadyFixture(AppStore(client: backend))
    store.items = [old]
    #expect(!old.canDelete && old.canRename)
    store.beginRename(old)
    #expect(store.renameText == old.name)
    store.renameText = "  \(newName)  "
    let task = store.confirmRename()
    #expect(store.operationActive)
    await task?.value
    #expect(store.items.first?.name == newName)
    #expect(await backend.recordedCalls().first == ["rename-lockscreen-wallpaper", "managed", "--name", newName, "--json"])
}

@Test(.timeLimit(.minutes(1))) @MainActor func blankNamesUnknownCapabilityAndBusyGateNeverInvokeBackend() async throws {
    let backend = ScriptedBackend([])
    let store = catalogReadyFixture(AppStore(client: backend))
    let legacy = try item("legacy", canRename: nil)
    #expect(!legacy.canRename)
    store.beginRename(legacy)
    #expect(store.renameCandidate == nil)
    let allowed = try item("allowed", selection: "unknown")
    store.beginRename(allowed)
    store.renameText = " \n \t "
    #expect(store.confirmRename() == nil)
    #expect(store.failure?.code == "invalid_name")
    store.renameText = "有效名称"
    store.operationActive = true
    #expect(store.confirmRename() == nil)
    #expect(await backend.recordedCalls().isEmpty)
}

@Test(.timeLimit(.minutes(1))) @MainActor func refreshCompletionWakesWaitingJobsButPreservesIntentionalPause() async throws {
    for intentionallyPaused in [false, true] {
        let readGate = AsyncGate()
        var steps: [ScriptedBackend.Step] = [
            .init(command: "list", result: .success(try listing([])), gate: readGate)
        ]
        if !intentionallyPaused {
            steps += [
                .init(command: "install", result: .success(try install("confirmed"))),
                .init(command: "list", result: .success(try listing([item("confirmed")])))
            ]
        }
        let backend = ScriptedBackend(steps)
        let store = catalogReadyFixture(AppStore(client: backend))
        let refresh = store.refresh()
        await backend.waitForCalls(1)
        #expect(store.isReading)
        // Equivalent to confirmation completing while the manual/startup list is held.
        store.queue.append(job("confirmed"))
        store.queue.paused = intentionallyPaused
        #expect(store.runQueue() == nil)
        #expect(store.queue.jobs[0].status == .waiting)
        await readGate.release()
        await refresh?.value
        #expect(!store.isReading)
        let commands = await backend.recordedCalls().map { $0[0] }
        if intentionallyPaused {
            #expect(commands == ["list-lockscreen-wallpapers"])
            #expect(store.queue.paused)
            #expect(store.queue.jobs[0].status == .waiting)
        } else {
            #expect(commands == ["list-lockscreen-wallpapers", "install-live-lockscreen", "list-lockscreen-wallpapers"])
            #expect(store.queue.jobs[0].status == .imported)
            #expect(store.items.map(\.id) == ["confirmed"])
        }
    }
}

private func recoveryListing(_ id: String) throws -> BackendEvent {
    try event(["version": 1, "type": "result", "command": "list", "items": [], "backend_state": "recovery_required", "backup_id": id])
}

@Test(.timeLimit(.minutes(1))) @MainActor func restoreCannotOverlapReadPreparationOrUseStaleBackup() async throws {
    let readGate = AsyncGate(), precheckGate = AsyncGate()
    let backend = ScriptedBackend([
        .init(command: "list", result: .success(try recoveryListing("latest")), gate: readGate),
        .init(command: "restore", result: .success(try event(["version": 1, "type": "result", "command": "restore", "status": "planned", "backup_id": "latest"])), gate: precheckGate),
        .init(command: "restore", result: .success(try event(["version": 1, "type": "result", "command": "restore", "status": "restored", "backup_id": "latest"]))),
        .init(command: "list", result: .success(try listing([])))
    ])
    let store = catalogReadyFixture(AppStore(client: backend))
    store.backendState = "recovery_required"; store.backupID = "old"; store.restoreCandidate = "old"
    let read = store.refresh()
    await backend.waitForCalls(1)
    #expect(store.prepareRestore() == nil && store.confirmRestore() == nil)
    await readGate.release(); await read?.value
    #expect(store.restoreCandidate == "old" && store.backupID == "latest")
    #expect(store.confirmRestore() == nil)
    store.isPreparing = true
    #expect(store.prepareRestore() == nil)
    store.isPreparing = false
    let precheck = store.prepareRestore()
    await backend.waitForCalls(2)
    #expect(store.operationActive && store.refresh() == nil && store.confirmRestore() == nil)
    await precheckGate.release(); await precheck?.value
    #expect(store.restoreCandidate == "latest")
    store.isPreparing = true
    #expect(store.confirmRestore() == nil)
    store.isPreparing = false
    await store.confirmRestore()?.value
    #expect(store.backendState == "ready" && store.queue.paused && !store.operationActive)
    #expect(await backend.recordedCalls().count == 4)
}

@Test(.timeLimit(.minutes(1))) @MainActor func readOnlyPreparationCanRunDuringImportAndDraftEditGateIsSeparate() async throws {
    let importGate = AsyncGate()
    let catalog = ScriptedBackend([
        .init(command: "install", result: .success(try install("running")), gate: importGate),
        .init(command: "list", result: .success(try listing([])))
    ])
    let metadata = ScriptedBackend([.init(command: "probe", result: .success(try event([
        "version": 1, "type": "result", "command": "probe", "input_path": "/tmp/new.mov", "duration_seconds": 6,
        "track_start_seconds": 2, "display_width": 1080, "display_height": 1920,
        "source_id": "source", "variant_id": "variant", "exists": false
    ])))])
    let store = catalogReadyFixture(AppStore(client: catalog, preparation: VideoPreparationService(backend: metadata)))
    store.queue.append(job("running"))
    let importing = store.runQueue()
    await catalog.waitForCalls(1)
    await store.prepare([URL(fileURLWithPath: "/tmp/new.mov")])?.value
    let draft = try #require(store.drafts.first)
    #expect(store.operationActive && store.editorPresented && store.canEditDraft(id: draft.id))
    #expect(draft.trackStart == 2 && draft.width == 1080)
    store.isPreparing = true; #expect(!store.canEditDraft(id: draft.id)); store.isPreparing = false
    store.drafts = []; #expect(!store.canEditDraft(id: draft.id))
    await importGate.release(); await importing?.value
}

@Test(.timeLimit(.minutes(1))) @MainActor func requestedQuitKeepsCurrentOperationBusyAndCancelsOnlyWaitingJobs() async throws {
    let importGate = AsyncGate(), listGate = AsyncGate()
    let backend = ScriptedBackend([
        .init(command: "install", result: .success(try install("running")), gate: importGate),
        .init(command: "list", result: .success(try listing([])), gate: listGate)
    ])
    var quitReplies = 0
    let store = catalogReadyFixture(AppStore(client: backend, completeDeferredQuit: { quitReplies += 1 }))
    store.queue.append(job("running")); store.queue.append(job("waiting"))
    let running = store.runQueue()
    await backend.waitForCalls(1)
    store.requestQuitAfterCurrent()
    #expect(store.queue.jobs[0].status == .running && store.queue.jobs[1].status == .cancelled)
    #expect(store.operationActive && quitReplies == 0)
    await importGate.release(); await backend.waitForCalls(2)
    #expect(store.operationActive && quitReplies == 0)
    await listGate.release(); await running?.value
    #expect(!store.operationActive && quitReplies == 1 && store.queue.jobs[0].status == .imported)
}

@Test(.timeLimit(.minutes(1))) @MainActor func interpolationChoiceReachesProbeAndInstall() async throws {
    let metadata = ScriptedBackend([
        .init(command: "probe", result: .success(try event([
            "version": 1, "type": "result", "command": "probe", "input_path": "/tmp/dup.mov", "duration_seconds": 35.11,
            "track_start_seconds": 0, "display_width": 3840, "display_height": 2160,
            "source_id": "source", "variant_id": "plain-variant", "exists": false
        ]))),
        .init(command: "probe", result: .success(try event([
            "version": 1, "type": "result", "command": "probe", "input_path": "/tmp/dup.mov", "duration_seconds": 35.11,
            "track_start_seconds": 0, "display_width": 3840, "display_height": 2160,
            "source_id": "source", "variant_id": "smooth-variant", "exists": false
        ])))
    ])
    let catalog = ScriptedBackend([
        .init(command: "install", result: .success(try install("smooth-variant"))),
        .init(command: "list", result: .success(try listing([])))
    ])
    let store = catalogReadyFixture(AppStore(client: catalog, preparation: VideoPreparationService(backend: metadata)))
    await store.prepare([URL(fileURLWithPath: "/tmp/dup.mov")])?.value
    #expect(store.drafts.first?.processing.interpolateFps == nil)
    store.drafts[0].processing.interpolateFps = 240
    await store.confirmDrafts()?.value
    let calls = await metadata.recordedCalls()
    #expect(calls.count == 2 && !calls[0].contains("--interpolate-fps"))
    let probeRate = try #require(calls[1].firstIndex(of: "--interpolate-fps"))
    #expect(calls[1][probeRate + 1] == "240")
    await catalog.waitForCalls(1)
    let installArguments = await catalog.recordedCalls().first ?? []
    let installRate = try #require(installArguments.firstIndex(of: "--interpolate-fps"))
    #expect(installArguments[installRate + 1] == "240")
    #expect(store.queue.jobs.first?.variantID == "smooth-variant")
    #expect(store.queue.jobs.first?.draft.displayName == store.queue.jobs.first?.draft.name)
}

@Test(.timeLimit(.minutes(1))) @MainActor func frameAnalysisAndHiddenTidyingDoNotChangeNewProbeAndInstallRequests() async throws {
    let metadata = ScriptedBackend([
        .init(command: "probe", result: .success(try event([
            "version": 1, "type": "result", "command": "probe", "input_path": "/tmp/dup.mov", "duration_seconds": 35.11,
            "track_start_seconds": 0, "display_width": 3840, "display_height": 2160,
            "source_id": "source", "variant_id": "plain-variant", "exists": false
        ]))),
        .init(command: "diagnose", result: .success(try event([
            "version": 1, "type": "result", "command": "diagnose", "input_path": "/tmp/dup.mov", "duration_seconds": 35.11,
            "nominal_fps": 119.994, "width": 3840, "height": 2160, "display_width": 3840, "display_height": 2160,
            "frames": 4213, "frame_durations": [["seconds": 0.008333, "count": 2696]], "irregular_timing": true,
            "duplicate_frames": 600, "duplicate_ratio": 0.142, "effective_fps": 102.905, "typical_distance": 0.165,
            "distance_percentiles": [0.007, 0.062, 0.165, 0.234, 0.352], "recommend_tidy": true, "temporal_layers": NSNull()
        ]))),
        .init(command: "probe", result: .success(try event([
            "version": 1, "type": "result", "command": "probe", "input_path": "/tmp/dup.mov", "duration_seconds": 35.11,
            "track_start_seconds": 0, "display_width": 3840, "display_height": 2160,
            "source_id": "source", "variant_id": "plain-variant", "exists": false
        ])))
    ])
    let catalog = ScriptedBackend([
        .init(command: "install", result: .success(try install("plain-variant"))),
        .init(command: "list", result: .success(try listing([])))
    ])
    let store = catalogReadyFixture(AppStore(client: catalog, preparation: VideoPreparationService(backend: metadata)))
    await store.prepare([URL(fileURLWithPath: "/tmp/dup.mov")])?.value
    let draft = try #require(store.drafts.first)
    #expect(draft.frameAnalysis == nil && draft.processing == VideoProcessingOptions())
    await store.analyzeFrames(draftID: draft.id)?.value
    let analysis = try #require(store.drafts.first?.frameAnalysis)
    #expect(analysis.recommendTidy && analysis.duplicateFrames == 600)
    // Legacy helper recommendations remain decodable but do not enable processing.
    #expect(store.drafts.first?.processing == VideoProcessingOptions())
    await store.confirmDrafts()?.value
    let calls = await metadata.recordedCalls()
    #expect(calls.count == 3 && calls[1].first == "diagnose-lockscreen-video")
    #expect(!calls[2].contains("--tidy-frames") && !calls[0].contains("--tidy-frames"))
    #expect(!calls[2].contains("--interpolate-fps"))
    await catalog.waitForCalls(1)
    let installArguments = await catalog.recordedCalls().first ?? []
    #expect(installArguments.first == BackendCommand.install.executableArgument && !installArguments.contains("--tidy-frames"))
    #expect(!installArguments.contains("--interpolate-fps"))
    #expect(store.queue.jobs.first?.variantID == "plain-variant" && store.queue.jobs.first?.draft.processing == VideoProcessingOptions())
}

private func reorderResult(_ status: String = "reordered") throws -> BackendEvent {
    try event(["version": 1, "type": "result", "command": "reorder", "status": status, "backup_id": "reorder-backup"])
}

@Test(.timeLimit(.minutes(1))) @MainActor func reorderSavesCompleteDraftAndPreservesUserQueuePause() async throws {
    let a = try item("a"), b = try item("b"), c = try item("c")
    let backend = ScriptedBackend([
        .init(command: "reorder", result: .success(try reorderResult())),
        .init(command: "list", result: .success(try listing([c, b, a])))
    ])
    let store = catalogReadyFixture(AppStore(client: backend))
    store.items = [a, b, c]; store.search = "a"; store.queue.paused = true
    #expect(store.beginReorder())
    #expect(store.search.isEmpty && store.filteredItems.count == 3)
    store.moveReorderItem(id: "c", before: "a")
    store.moveReorderItem(id: "a", before: nil)
    #expect(store.orderedItems.map(\.id) == ["c", "b", "a"] && store.reorderDirty)
    await store.confirmReorder()?.value
    #expect(!store.isReordering && store.queue.paused && !store.operationActive)
    #expect(store.items.map(\.id) == ["c", "b", "a"])
    #expect(await backend.recordedCalls() == [["reorder-lockscreen-wallpapers", "c", "b", "a", "--json"], BackendArguments.list])
}

@Test @MainActor func reorderGatesEveryMutationAndPreparationEntryWithoutChangingImportPreparationPolicy() async throws {
    let backend = ScriptedBackend([])
    let store = catalogReadyFixture(AppStore(client: backend))
    let a = try item("a"), b = try item("b")
    store.items = [a, b]
    store.editorPresented = true; #expect(!store.beginReorder()); store.editorPresented = false
    store.isPreparing = true; #expect(!store.beginReorder()); store.isPreparing = false
    store.isReading = true; #expect(!store.beginReorder()); store.isReading = false
    store.operationActive = true
    #expect(!store.beginReorder() && store.canPrepareVideos)
    store.operationActive = false
    store.renameCandidate = a; #expect(!store.beginReorder()); store.renameCandidate = nil
    #expect(store.beginReorder())
    #expect(!store.mayMutate && !store.canPrepareVideos)
    store.pickVideos() // Must return before creating an NSOpenPanel.
    #expect(store.prepare([URL(fileURLWithPath: "/tmp/never-probe.mov")]) == nil)
    #expect(store.confirmDrafts() == nil && store.runQueue() == nil && store.resumeQueue() == nil)
    store.beginRename(a); #expect(store.renameCandidate == nil)
    store.beginDeletion(a); #expect(store.failure == nil && store.deleteCandidate == nil)
    store.backendState = "recovery_required"; store.backupID = "backup"; store.restoreCandidate = "backup"
    #expect(!store.canPrepareRestore && store.prepareRestore() == nil && store.confirmRestore() == nil)
    #expect(await backend.recordedCalls().isEmpty)
}

@Test @MainActor func reorderRejectsStaleForeignAndUnknownDragSessionsAndCoversFirstLastMoves() async throws {
    let store = catalogReadyFixture(AppStore(client: ScriptedBackend([])))
    store.items = try [item("a"), item("b"), item("c")]
    let first = try #require(store.beginReorderDrag(id: "a"))
    #expect(store.acceptsReorderDrag(first))
    #expect(!store.acceptsReorderDrag(ReorderDragPayload(id: "a", token: UUID())))
    #expect(store.beginReorderDrag(id: "foreign") == nil)
    store.moveReorderItem(id: "a", before: nil)
    #expect(store.reorderDraft == ["b", "c", "a"])
    store.moveReorderItem(id: "a", before: "b")
    #expect(store.reorderDraft == ["a", "b", "c"])
    store.moveReorderItem(id: "a", before: "a")
    store.moveReorderItem(id: "a", before: "foreign")
    store.moveReorderItem(id: "foreign", before: nil)
    #expect(store.reorderDraft == ["a", "b", "c"])
    store.endReorderDrag(token: first.token)
    #expect(!store.acceptsReorderDrag(first) && store.reorderDrag == nil)
    let next = try #require(store.beginReorderDrag(id: "c"))
    store.endReorderDrag(token: first.token)
    #expect(store.acceptsReorderDrag(next))
    store.endReorderDrag(token: next.token)
    #expect(store.reorderDrag == nil)
    store.cancelReorder()
    #expect(!store.isReordering)
}

@Test(.timeLimit(.minutes(1))) @MainActor func reorderRefreshReconcilesDraftWithoutRestartingQueueAndUnchangedSavesDoNoIO() async throws {
    let a = try item("a"), b = try item("b"), c = try item("c"), d = try item("d")
    let backend = ScriptedBackend([.init(command: "list", result: .success(try listing([b, c, d])))])
    let store = catalogReadyFixture(AppStore(client: backend))
    store.items = [a, b, c]
    #expect(store.beginReorder())
    store.queue.append(job("waiting"))
    store.moveReorderItem(id: "c", before: "a")
    await store.refresh()?.value
    #expect(store.reorderDraft == ["c", "b", "d"])
    #expect(store.queue.jobs.first?.status == .waiting)
    store.moveReorderItem(id: "b", before: "c")
    #expect(!store.reorderDirty)
    store.queue.paused = true
    #expect(store.confirmReorder() == nil)
    #expect(!store.isReordering)
    #expect(await backend.recordedCalls().count == 1)
}

@Test(.timeLimit(.minutes(1))) @MainActor func savedReorderSurvivesFailedRefreshWithoutAnotherSubmission() async throws {
    let a = try item("a"), b = try item("b")
    let backend = ScriptedBackend([
        .init(command: "reorder", result: .success(try reorderResult())),
        .init(command: "list", result: .failure(BackendFailure(code: "io_error", message: "read fixture failure"))),
        .init(command: "list", result: .success(try listing([b, a])))
    ])
    let store = catalogReadyFixture(AppStore(client: backend))
    store.items = [a, b]; #expect(store.beginReorder())
    store.queue.append(job("waiting"))
    store.moveReorderItem(id: "b", before: "a")
    await store.confirmReorder()?.value
    #expect(!store.isReordering && store.queue.paused && store.failure == nil)
    #expect(store.notice == L10n.text("ui.notice.order_saved") && store.libraryRefreshFailure != nil)
    #expect(store.confirmReorder() == nil)
    await store.refresh()?.value
    #expect(store.items == [b, a] && store.queue.jobs.first?.status == .waiting)
    #expect(await backend.recordedCalls().filter { $0.first == BackendCommand.reorder.executableArgument }.count == 1)
}

@Test(.timeLimit(.minutes(1))) @MainActor func reorderSaveAndQuitWaitsForReadAndRepliesExactlyOnce() async throws {
    let a = try item("a"), b = try item("b")
    let saveGate = AsyncGate(), readGate = AsyncGate()
    let backend = ScriptedBackend([
        .init(command: "reorder", result: .success(try reorderResult()), gate: saveGate),
        .init(command: "list", result: .success(try listing([b, a])), gate: readGate)
    ])
    var completed = 0, cancelled = 0
    let store = catalogReadyFixture(AppStore(client: backend, completeDeferredQuit: { completed += 1 }, cancelDeferredQuit: { cancelled += 1 }))
    store.items = [a, b]; #expect(store.beginReorder())
    store.queue.append(job("waiting")); store.moveReorderItem(id: "b", before: "a")
    let task = store.confirmReorder(quitAfterSaving: true)
    await backend.waitForCalls(1)
    #expect(store.quitPending && store.operationActive && completed == 0)
    #expect(store.confirmReorder(quitAfterSaving: true) == nil)
    #expect(store.queue.jobs.first?.status == .waiting)
    await saveGate.release(); await backend.waitForCalls(2)
    #expect(store.operationActive && completed == 0 && store.queue.jobs.first?.status == .cancelled)
    await readGate.release(); await task?.value
    #expect(completed == 1 && cancelled == 0 && !store.isReordering)
    store.requestQuitAfterCurrent()
    #expect(completed == 1)
}

@Test(.timeLimit(.minutes(1))) @MainActor func failedReorderCancelsDeferredQuitAndKeepsDraftAndWaitingJobs() async throws {
    let backend = ScriptedBackend([.init(command: "reorder", result: .failure(BackendFailure(code: "catalog_changed", message: "fixture conflict")))])
    var completed = 0, cancelled = 0
    let store = catalogReadyFixture(AppStore(client: backend, completeDeferredQuit: { completed += 1 }, cancelDeferredQuit: { cancelled += 1 }))
    store.items = try [item("a"), item("b")]; #expect(store.beginReorder())
    store.queue.append(job("waiting")); store.moveReorderItem(id: "b", before: "a")
    await store.confirmReorder(quitAfterSaving: true)?.value
    #expect(store.reorderDraft == ["b", "a"] && !store.quitPending && !store.operationActive)
    #expect(cancelled == 1 && completed == 0 && store.queue.paused)
    #expect(store.queue.jobs.first?.status == .waiting)
    store.cancelReorder(resumeQueue: false)
    #expect(!store.isReordering && store.queue.paused)
}


private func loopResult(_ candidates: [LoopCandidate] = [], reason: String? = "no_match") throws -> BackendEvent {
    try event(["version": 1, "type": "result", "command": "loop_analysis", "input_path": "/tmp/loop.mov",
               "duration_seconds": 20, "nominal_fps": 60, "frames": 1200,
               "candidates": JSONSerialization.jsonObject(with: JSONEncoder().encode(candidates)), "reason": reason as Any? ?? NSNull()])
}

private func frameResult(frames: Int = 1200) throws -> BackendEvent {
    try event(["version": 1, "type": "result", "command": "diagnose", "input_path": "/tmp/loop.mov",
               "frames": frames, "nominal_fps": 60, "effective_fps": 60, "duplicate_frames": 0,
               "duplicate_ratio": 0, "irregular_timing": false, "recommend_tidy": false])
}

private func loopDraft() -> VideoDraft {
    VideoDraft(url: URL(fileURLWithPath: "/tmp/loop.mov"), duration: 20, width: 1920, height: 1080, trackStart: 3)
}

@Test(.timeLimit(.minutes(1))) @MainActor func immediateAnalysisCancellationNeverStartsEitherHelper() async throws {
    for kind in [DraftAnalysisKind.frames, .loop] {
        let backend = ScriptedBackend([])
        let store = catalogReadyFixture(AppStore(client: backend)), draft = loopDraft()
        store.drafts = [draft]; store.editorPresented = true
        let task = try #require(kind == .frames ? store.analyzeFrames(draftID: draft.id) : store.analyzeLoop(draftID: draft.id))
        // There is no suspension before cancellation, so the MainActor task
        // cannot reach the preparation service before its request is invalidated.
        store.cancelAnalysis()
        #expect(task.isCancelled && store.isAnalysisFinishing && store.isAnalysisBusy)
        #expect(store.analyzingDraftID == nil && store.analysisKind == nil && store.analysisFraction == nil)
        #expect(store.analyzeFrames(draftID: draft.id) == nil && store.analyzeLoop(draftID: draft.id) == nil)
        #expect(store.confirmDrafts() == nil)
        await task.value
        #expect(await backend.recordedCalls().isEmpty)
        #expect(!store.isAnalysisBusy && !store.isAnalysisFinishing)
        #expect(store.canAnalyzeDraft(id: draft.id) && store.canAnalyzeLoop(id: draft.id))
        #expect(store.drafts[0].frameAnalysis == nil && store.drafts[0].frameAnalysisMessage == nil)
        #expect(store.drafts[0].loopAnalysis == nil && store.drafts[0].loopAnalysisMessage == nil)
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func cancellingOnlyTheReturnedAnalysisTaskPreservesTheCurrentRequest() async throws {
    for kind in [DraftAnalysisKind.frames, .loop] {
        let command = kind == .frames ? "diagnose" : "loop_analysis"
        let result = try (kind == .frames ? frameResult() : loopResult())
        let backend = ScriptedBackend([.init(command: command, result: .success(result))])
        let store = catalogReadyFixture(AppStore(client: backend)), draft = loopDraft()
        store.drafts = [draft]; store.editorPresented = true
        let task = try #require(kind == .frames ? store.analyzeFrames(draftID: draft.id) : store.analyzeLoop(draftID: draft.id))
        // Cancellation alone does not invalidate the store's request token.
        // This backend deliberately returns its terminal result when cancelled.
        task.cancel()
        await task.value
        #expect(await backend.recordedCalls().count == 1)
        if kind == .frames { #expect(store.drafts[0].frameAnalysis?.frames == 1200) }
        else { #expect(store.drafts[0].loopAnalysis?.reason == "no_match") }
        #expect(!store.isAnalysisBusy && store.analysisFraction == nil)
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func frameReanalysisKeepsThePreviousResultUntilAReplacementSucceeds() async throws {
    for completion in ["success", "failure", "cancelled"] {
        let gate = AsyncGate()
        let replacement: Result<BackendEvent, BackendFailure> = completion == "failure"
            ? .failure(BackendFailure(code: "io_error", message: "Reanalysis failed"))
            : .success(try frameResult(frames: 600))
        let backend = ScriptedBackend([
            .init(command: "diagnose", result: .success(try frameResult())),
            .init(command: "diagnose", result: replacement, gate: gate)
        ])
        let store = catalogReadyFixture(AppStore(client: backend)), draft = loopDraft()
        store.drafts = [draft]; store.editorPresented = true
        await store.analyzeFrames(draftID: draft.id)?.value
        let previous = try #require(store.drafts[0].frameAnalysis)
        store.drafts[0].frameAnalysisMessage = "Previous failure"
        let task = try #require(store.analyzeFrames(draftID: draft.id))
        #expect(store.drafts[0].frameAnalysis == previous && store.drafts[0].frameAnalysisMessage == nil)
        await backend.waitForCalls(2)
        #expect(store.drafts[0].frameAnalysis == previous && store.isAnalysisBusy)
        if completion == "cancelled" { store.cancelAnalysis() }
        await gate.release(); await task.value
        if completion == "success" { #expect(store.drafts[0].frameAnalysis?.frames == 600) }
        else { #expect(store.drafts[0].frameAnalysis == previous) }
        #expect((store.drafts[0].frameAnalysisMessage != nil) == (completion == "failure"))
        #expect(store.drafts[0].edit == draft.edit && !store.isAnalysisBusy)
        #expect(await backend.recordedCalls().count == 2)
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func loopReanalysisClearsPreviousResultsSettingsAndAppliedCandidateImmediately() async throws {
    let previous = LoopCandidate(startSeconds: 2, endSeconds: 8, score: 0.85, frames: 360)
    let replacement = LoopCandidate(startSeconds: 3, endSeconds: 7, score: 0.95, frames: 240)
    for completion in ["success", "failure", "cancelled"] {
        let gate = AsyncGate()
        let outcome: Result<BackendEvent, BackendFailure> = completion == "failure"
            ? .failure(BackendFailure(code: "io_error", message: "Reanalysis failed"))
            : .success(try loopResult([replacement], reason: nil))
        let backend = ScriptedBackend([
            .init(command: "loop_analysis", result: .success(try loopResult([previous], reason: nil))),
            .init(command: "loop_analysis", result: outcome, gate: gate)
        ])
        let store = catalogReadyFixture(AppStore(client: backend)), draft = loopDraft()
        store.drafts = [draft]; store.editorPresented = true
        await store.analyzeLoop(draftID: draft.id)?.value
        store.applyLoopCandidate(previous, draftID: draft.id)
        #expect(store.drafts[0].loopAnalysis?.candidates == [previous])
        #expect(store.drafts[0].loopAnalysisSettings != nil && store.drafts[0].appliedLoopCandidate == previous)
        store.drafts[0].loopAnalysisMessage = "Previous failure"
        let settings = store.drafts[0].loopSearchSettings
        let task = try #require(store.analyzeLoop(draftID: draft.id))
        #expect(store.drafts[0].loopAnalysis == nil && store.drafts[0].loopAnalysisMessage == nil)
        #expect(store.drafts[0].loopAnalysisSettings == nil && store.drafts[0].appliedLoopCandidate == nil)
        await backend.waitForCalls(2)
        #expect(store.drafts[0].loopAnalysis == nil && store.isAnalysisBusy)
        if completion == "cancelled" { store.cancelAnalysis() }
        await gate.release(); await task.value
        if completion == "success" {
            #expect(store.drafts[0].loopAnalysis?.candidates == [replacement])
            #expect(store.drafts[0].loopAnalysisSettings == settings)
        } else {
            #expect(store.drafts[0].loopAnalysis == nil && store.drafts[0].loopAnalysisSettings == nil)
        }
        #expect((store.drafts[0].loopAnalysisMessage != nil) == (completion == "failure"))
        #expect(store.drafts[0].appliedLoopCandidate == nil && store.drafts[0].loopSearchSettings == settings)
        #expect(!store.isAnalysisBusy)
        #expect(await backend.recordedCalls().count == 2)
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func analysisCompletionRelocatesItsDraftAndDiscardsResultsForRemovedDrafts() async throws {
    for kind in [DraftAnalysisKind.frames, .loop] {
        for removeDraft in [false, true] {
            let gate = AsyncGate()
            let command = kind == .frames ? "diagnose" : "loop_analysis"
            let result = try (kind == .frames ? frameResult() : loopResult())
            let backend = ScriptedBackend([.init(command: command, result: .success(result), gate: gate)])
            let store = catalogReadyFixture(AppStore(client: backend)), draft = loopDraft(), other = loopDraft()
            store.drafts = [draft, other]; store.editorPresented = true
            let task = try #require(kind == .frames ? store.analyzeFrames(draftID: draft.id) : store.analyzeLoop(draftID: draft.id))
            await backend.waitForCalls(1)
            store.drafts = removeDraft ? [other] : [other, draft]
            await gate.release(); await task.value
            #expect(store.drafts[0].id == other.id)
            #expect(store.drafts[0].frameAnalysis == nil && store.drafts[0].loopAnalysis == nil)
            if !removeDraft {
                if kind == .frames { #expect(store.drafts[1].frameAnalysis?.frames == 1200) }
                else { #expect(store.drafts[1].loopAnalysis?.reason == "no_match") }
            }
            #expect(!store.isAnalysisBusy && store.analysisFraction == nil)
        }
    }
}

@Test @MainActor func appliedLoopCandidatesStayAvailableAndUseTheirOwnScore() async throws {
    let a = LoopCandidate(startSeconds: 2, endSeconds: 6, score: 0.91, frames: 240)
    let b = LoopCandidate(startSeconds: 8, endSeconds: 12, score: 0.83, frames: 240)
    let backend = ScriptedBackend([.init(command: "loop_analysis", result: .success(try loopResult([a, b], reason: nil)))])
    let store = catalogReadyFixture(AppStore(client: backend))
    var draft = loopDraft(); draft.edit.speed = 0.5
    store.drafts = [draft]; store.editorPresented = true
    await store.analyzeLoop(draftID: draft.id)?.value
    store.applyLoopCandidate(a, draftID: draft.id)
    #expect(store.drafts[0].loopAnalysisIsCurrent && store.drafts[0].currentLoopSeam == a.score)
    #expect(store.drafts[0].loopAnalysis?.candidates == [a, b])
    var renamed = store.drafts[0]; renamed.name = "自己的名称"; renamed.nameWasEdited = true
    store.updateDraft(renamed)
    store.applyLoopCandidate(b, draftID: draft.id)
    #expect(store.drafts[0].edit == ClipEdit(start: 8, end: 12, speed: 0.5))
    #expect(store.drafts[0].loopAnalysis?.candidates == [a, b] && store.drafts[0].currentLoopSeam == b.score)
    #expect(store.drafts[0].displayName == "自己的名称")
    var manual = store.drafts[0]; manual.edit.start = 8.25
    store.updateDraft(manual)
    #expect(store.drafts[0].loopAnalysis == nil && store.drafts[0].appliedLoopCandidate == nil)
    #expect(!store.drafts[0].loopAnalysisIsCurrent && store.drafts[0].currentLoopSeam == nil)
    store.applyLoopCandidate(a, draftID: draft.id)
    #expect(store.drafts[0].edit.start == 8.25)
}

@Test(.timeLimit(.minutes(1))) @MainActor func loopAnalysisForwardsOutputSettingsAndAppliesOnlySourceSelection() async throws {
    let candidate = LoopCandidate(startSeconds: 4, endSeconds: 10, score: 0.91, frames: 360)
    let backend = ScriptedBackend([.init(command: "loop_analysis", result: .success(try loopResult([candidate], reason: nil)))])
    let store = catalogReadyFixture(AppStore(client: backend))
    var draft = loopDraft(); draft.edit = ClipEdit(start: 2, end: 11, speed: 0.5)
    draft.processing.interpolateFps = 240; draft.name = "用户名称"; draft.nameWasEdited = true
    store.drafts = [draft]; store.editorPresented = true
    await store.analyzeLoop(draftID: draft.id)?.value
    #expect(store.drafts[0].loopAnalysis?.candidates == [candidate])
    #expect(await backend.recordedCalls() == [["analyze-lockscreen-loop", "/tmp/loop.mov", "--start", "2.0", "--end", "11.0", "--speed", "0.5", "--interpolate-fps", "240", "--min-seconds", "2", "--max-seconds", "9.0", "--json"]])
    store.applyLoopCandidate(candidate, draftID: draft.id)
    let applied = store.drafts[0]
    #expect(applied.edit == ClipEdit(start: 4, end: 10, speed: 0.5))
    #expect(applied.processing.interpolateFps == 240 && applied.name == "用户名称" && applied.nameWasEdited)
    #expect(applied.url == draft.url && applied.trackStart == 3 && applied.loopAnalysis?.candidates == [candidate])
    #expect(store.queue.jobs.isEmpty)
}

@Test(.timeLimit(.minutes(1))) @MainActor func cancelAnalysisWaitsForHelperAndBothModesRejectLateProgressAndResults() async throws {
    let firstGate = AsyncGate(), nextGate = AsyncGate()
    let candidate = LoopCandidate(startSeconds: 2, endSeconds: 6, score: 0.85, frames: 240)
    let backend = ScriptedBackend([
        .init(command: "diagnose", result: .success(try frameResult()), gate: firstGate),
        .init(command: "loop_analysis", result: .success(try loopResult([candidate], reason: nil)), gate: nextGate)
    ])
    let store = catalogReadyFixture(AppStore(client: backend)), draft = loopDraft()
    store.drafts = [draft]; store.editorPresented = true
    let first = store.analyzeFrames(draftID: draft.id)
    await backend.waitForCalls(1)
    try await backend.emitProgress(call: 0, fraction: 0.2)
    #expect(store.analysisFraction == 0.2)
    store.cancelAnalysis()
    #expect(store.isAnalysisFinishing && store.isAnalysisBusy && store.analysisFraction == nil)
    #expect(store.analyzeLoop(draftID: draft.id) == nil && store.analyzeFrames(draftID: draft.id) == nil)
    #expect(store.confirmDrafts() == nil)
    try await backend.emitProgress(call: 0, fraction: 0.95)
    #expect(store.analysisFraction == nil)
    await firstGate.release(); await first?.value
    #expect(!store.isAnalysisBusy && store.drafts[0].frameAnalysis == nil)
    let next = store.analyzeLoop(draftID: draft.id)
    await backend.waitForCalls(2)
    try await backend.emitProgress(call: 0, fraction: 0.99)
    #expect(store.analysisFraction == nil && store.analysisKind == .loop)
    try await backend.emitProgress(call: 1, fraction: 0.4)
    #expect(store.analysisFraction == 0.4)
    await nextGate.release(); await next?.value
    #expect(store.drafts[0].loopAnalysis?.candidates == [candidate] && !store.isAnalysisBusy)
    try await backend.emitProgress(call: 0, fraction: 0.9)
    #expect(store.analysisFraction == nil)
}

@Test(.timeLimit(.minutes(1))) @MainActor func changingLoopSettingsCancelsRunningAnalysisAndRejectsItsTerminal() async throws {
    let gate = AsyncGate()
    let backend = ScriptedBackend([.init(command: "loop_analysis", result: .success(try loopResult()), gate: gate)])
    let store = catalogReadyFixture(AppStore(client: backend)), draft = loopDraft()
    store.drafts = [draft]; store.editorPresented = true
    let task = store.analyzeLoop(draftID: draft.id)
    await backend.waitForCalls(1)
    var updated = store.drafts[0]; updated.processing.interpolateFps = 120
    store.updateDraft(updated)
    #expect(store.isAnalysisFinishing && store.analysisKind == nil && store.drafts[0].loopAnalysis == nil)
    try await backend.emitProgress(call: 0, fraction: 0.8)
    #expect(store.analysisFraction == nil)
    await gate.release(); await task?.value
    #expect(store.drafts[0].loopAnalysis == nil && store.drafts[0].loopAnalysisMessage == nil && !store.isAnalysisBusy)
}

@Test(.timeLimit(.minutes(1))) @MainActor func loopCandidateInvalidationTracksOnlySelectionAndOutputSettings() async throws {
    let candidate = LoopCandidate(startSeconds: 2, endSeconds: 6, score: 0.9, frames: 240)
    for change in 0..<6 {
        let backend = ScriptedBackend([.init(command: "loop_analysis", result: .success(try loopResult([candidate], reason: nil)))])
        let store = catalogReadyFixture(AppStore(client: backend)), draft = loopDraft()
        store.drafts = [draft]; store.editorPresented = true
        await store.analyzeLoop(draftID: draft.id)?.value
        var changed = store.drafts[0]
        switch change {
        case 0: changed.name = "New name"; changed.nameWasEdited = true
        case 1: changed.edit.start = 1
        case 2: changed.edit.end = 19
        case 3: changed.edit.speed = 0.5
        case 4: changed.processing.quality = .high
        default: changed.processing.interpolateFps = 240
        }
        store.updateDraft(changed)
        #expect((store.drafts[0].loopAnalysis != nil) == (change == 0 || change == 4))
        if change != 0 && change != 4 {
            store.applyLoopCandidate(candidate, draftID: draft.id)
            #expect(store.drafts[0].edit == changed.edit)
        }
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func dismissAndReopenWaitsForCancelledAnalysisAndNeverPublishesOldFailure() async throws {
    let gate = AsyncGate()
    let backend = ScriptedBackend([.init(command: "loop_analysis", result: .failure(BackendFailure(code: "io_error", message: "old failure")), gate: gate)])
    let store = catalogReadyFixture(AppStore(client: backend)), draft = loopDraft()
    store.drafts = [draft]; store.editorPresented = true
    let task = store.analyzeLoop(draftID: draft.id)
    await backend.waitForCalls(1)
    store.cancelAnalysis(); store.editorPresented = false
    #expect(store.canPrepareVideos)
    store.editorPresented = true
    #expect(store.analyzeLoop(draftID: draft.id) == nil)
    await gate.release(); await task?.value
    #expect(store.drafts[0].loopAnalysisMessage == nil && store.failure == nil && !store.isAnalysisBusy)
}

@Test @MainActor func shortLoopWindowsAndUnverifiedCandidatesNeverApplyOrRun() async throws {
    let backend = ScriptedBackend([])
    let store = catalogReadyFixture(AppStore(client: backend))
    var draft = loopDraft(); draft.edit.end = 1.99
    store.drafts = [draft]; store.editorPresented = true
    #expect(!store.canAnalyzeLoop(id: draft.id) && store.analyzeLoop(draftID: draft.id) == nil)
    store.applyLoopCandidate(LoopCandidate(startSeconds: 0, endSeconds: 1, score: 1, frames: 60), draftID: draft.id)
    #expect(store.drafts[0].edit == draft.edit)
    #expect(await backend.recordedCalls().isEmpty)
}


@Test(.timeLimit(.minutes(1))) @MainActor func cancelledDecoderDoesNotBlockNewProbeOrOverwriteNewDraft() async throws {
    let gate = AsyncGate()
    let backend = ScriptedBackend([
        .init(command: "loop_analysis", result: .success(try loopResult()), gate: gate),
        .init(command: "probe", result: .success(try event([
            "version": 1, "type": "result", "command": "probe", "input_path": "/tmp/new-loop.mov", "duration_seconds": 20,
            "track_start_seconds": 0, "display_width": 1920, "display_height": 1080,
            "source_id": "new-source", "variant_id": "new-variant", "exists": false
        ]))),
        .init(command: "loop_analysis", result: .success(try loopResult()))
    ])
    let store = catalogReadyFixture(AppStore(client: backend)), original = loopDraft()
    store.drafts = [original]; store.editorPresented = true
    let old = store.analyzeLoop(draftID: original.id)
    await backend.waitForCalls(1)
    store.cancelAnalysis(); store.editorPresented = false; store.drafts = []
    await store.prepare([URL(fileURLWithPath: "/tmp/new-loop.mov")])?.value
    let new = try #require(store.drafts.first)
    #expect(new.id != original.id && store.editorPresented && store.isAnalysisFinishing)
    #expect(store.analyzeLoop(draftID: new.id) == nil)
    try await backend.emitProgress(call: 0, fraction: 0.9)
    #expect(store.analysisFraction == nil && store.drafts[0].loopAnalysis == nil)
    await gate.release(); await old?.value
    #expect(store.drafts[0].id == new.id && store.drafts[0].loopAnalysis == nil)
    await store.analyzeLoop(draftID: new.id)?.value
    #expect(store.drafts[0].loopAnalysis?.reason == "no_match")
    #expect(await backend.recordedCalls().count == 3)
}

@Test(.timeLimit(.minutes(1))) @MainActor func quittingDuringActiveAnalysisWaitsForHelperAndDiscardsItsResult() async throws {
    let gate = AsyncGate()
    let candidate = LoopCandidate(startSeconds: 2, endSeconds: 6, score: 0.9, frames: 240)
    let backend = ScriptedBackend([.init(command: "loop_analysis", result: .success(try loopResult([candidate], reason: nil)), gate: gate)])
    var replies = 0
    let store = catalogReadyFixture(AppStore(client: backend, completeDeferredQuit: { replies += 1 })), draft = loopDraft()
    store.drafts = [draft]; store.editorPresented = true
    let analysis = store.analyzeLoop(draftID: draft.id)
    await backend.waitForCalls(1)
    let delegate = PhontoAppDelegate()
    delegate.store = store; delegate.quitAlertResponse = { _ in .alertFirstButtonReturn }
    #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
    #expect(store.quitPending && store.isAnalysisFinishing && !store.operationActive && replies == 0)
    #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
    try await backend.emitProgress(call: 0, fraction: 0.99)
    #expect(store.analysisFraction == nil)
    await gate.release(); await analysis?.value
    #expect(replies == 1 && !store.isAnalysisBusy && store.drafts[0].loopAnalysis == nil)
    store.requestQuitAfterCurrent()
    #expect(replies == 1)
}

@Test(.timeLimit(.minutes(1))) @MainActor func quittingDuringCancelledAnalysisDrainStillWaitsAndRepliesOnce() async throws {
    let gate = AsyncGate()
    let backend = ScriptedBackend([.init(command: "diagnose", result: .failure(BackendFailure(code: "io_error", message: "cancelled helper failure")), gate: gate)])
    var replies = 0
    let store = catalogReadyFixture(AppStore(client: backend, completeDeferredQuit: { replies += 1 })), draft = loopDraft()
    store.drafts = [draft]; store.editorPresented = true
    let analysis = store.analyzeFrames(draftID: draft.id)
    await backend.waitForCalls(1)
    store.cancelAnalysis(); store.editorPresented = false; store.drafts = []
    #expect(store.isAnalysisFinishing && store.analyzingDraftID == nil)
    let delegate = PhontoAppDelegate()
    delegate.store = store; delegate.quitAlertResponse = { _ in .alertFirstButtonReturn }
    #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
    #expect(store.quitPending && replies == 0)
    await gate.release(); await analysis?.value
    #expect(replies == 1 && !store.isAnalysisBusy && store.failure == nil)
    store.requestQuitAfterCurrent()
    #expect(replies == 1)
}

@Test(.timeLimit(.minutes(1))) @MainActor func deferredQuitWaitsForBothImportAndAnalysisInEitherCompletionOrder() async throws {
    for importFinishesFirst in [true, false] {
        let importGate = AsyncGate(), analysisGate = AsyncGate()
        let catalog = ScriptedBackend([
            .init(command: "install", result: .success(try install("running")), gate: importGate),
            .init(command: "list", result: .success(try listing([])))
        ])
        let metadata = ScriptedBackend([.init(command: "loop_analysis", result: .success(try loopResult()), gate: analysisGate)])
        var replies = 0
        let store = catalogReadyFixture(AppStore(client: catalog, preparation: VideoPreparationService(backend: metadata), completeDeferredQuit: { replies += 1 }))
        store.queue.append(job("running")); store.queue.append(job("waiting"))
        let importing = store.runQueue()
        await catalog.waitForCalls(1)
        let draft = loopDraft(); store.drafts = [draft]; store.editorPresented = true
        let analysis = store.analyzeLoop(draftID: draft.id)
        await metadata.waitForCalls(1)
        let delegate = PhontoAppDelegate()
        delegate.store = store; delegate.quitAlertResponse = { _ in .alertFirstButtonReturn }
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        #expect(store.queue.jobs[1].status == .cancelled && store.isAnalysisFinishing && replies == 0)
        if importFinishesFirst {
            await importGate.release(); await importing?.value
            #expect(!store.operationActive && store.isAnalysisBusy && replies == 0)
            await analysisGate.release(); await analysis?.value
        } else {
            await analysisGate.release(); await analysis?.value
            #expect(store.operationActive && !store.isAnalysisBusy && replies == 0)
            await importGate.release(); await importing?.value
        }
        #expect(replies == 1 && !store.operationActive && !store.isAnalysisBusy)
        #expect(store.queue.jobs[0].status == .imported && store.drafts[0].loopAnalysis == nil)
        store.requestQuitAfterCurrent()
        #expect(replies == 1)
    }
}


@Test @MainActor func reorderDropsUseOnlyTheActiveNativeSessionAndPrivateType() async throws {
    let backend = ScriptedBackend([])
    let store = catalogReadyFixture(AppStore(client: backend))
    store.items = try [item("a"), item("b"), item("c")]
    let offered = ReorderDragPayload(id: "a", token: UUID())
    // An unactivated payload and a foreign ID cannot open a draft or touch the
    // backend. Native provider/type validation has separate collection tests.
    #expect(!store.acceptsReorderDrag(offered))
    #expect(!store.performReorderDrop(offered, before: nil))
    #expect(!store.activateReorderDrag(ReorderDragPayload(id: "foreign", token: UUID())))
    #expect(!store.isReordering)
    #expect(store.activateReorderDrag(offered))
    #expect(!store.acceptsReorderDrag(ReorderDragPayload(id: "", token: offered.token)))
    #expect(!store.performReorderDrop(ReorderDragPayload(id: offered.id, token: UUID()), before: nil))
    #expect(store.performReorderDrop(offered, before: nil))
    #expect(store.reorderDraft == ["b", "c", "a"] && store.reorderDrag == nil)
    // A completed or cancelled drag cannot move anything later, even during a
    // subsequent valid session that happens to be for the same library item.
    #expect(!store.performReorderDrop(offered, before: "b"))
    let next = try #require(store.beginReorderDrag(id: "a"))
    #expect(!store.performReorderDrop(offered, before: "b"))
    #expect(store.acceptsReorderDrag(next) && store.reorderDraft == ["b", "c", "a"])
    store.endReorderDrag(token: next.token)
    #expect(!store.performReorderDrop(next, before: "b"))
    #expect(store.reorderDraft == ["b", "c", "a"])
    #expect(await backend.recordedCalls().isEmpty)
}

@Test @MainActor func libraryRefreshKeepsStructuredFailureDetailsForTheBanner() async throws {
    let original = BackendFailure(code: "validation_failed", message: "Technical refresh failure",
                                  backupID: "synthetic-backup", detail: "Legacy English fallback",
                                  diagnostics: "Synthetic helper diagnostics",
                                  detailKey: "backend.detail.interpolation_dimensions",
                                  detailArguments: ["width": "3840", "height": "2160"])
    let store = catalogReadyFixture(AppStore(client: ScriptedBackend([.init(command: "list", result: .failure(original))])))
    await store.refresh()?.value
    let failure = try #require(store.libraryRefreshFailure)
    #expect(failure.code == "library_refresh_failed")
    #expect(failure.message == "Technical refresh failure" && failure.backupID == "synthetic-backup")
    #expect(failure.detailKey == original.detailKey && failure.detailArguments == original.detailArguments)
    #expect(failure.diagnostics == original.diagnostics)
    #expect(failure.localizedDetail(language: .english) == "The system frame interpolation processor does not support 3840×2160 frames.")
    #expect(failure.localizedDetail(language: .simplifiedChinese)?.contains("3840×2160") == true)
    #expect(failure.localizedDetail(language: .simplifiedChinese) != original.detail)
}

@Test @MainActor func preparationKeepsUserReasonSeparateFromTechnicalDiagnostics() async throws {
    let original = BackendFailure(code: "validation_failed", message: "Technical probe failure",
                                  detail: "Legacy fallback",
                                  detailKey: "backend.detail.interpolation_dimensions",
                                  detailArguments: ["width": "3840", "height": "2160"])
    let backend = ScriptedBackend([.init(command: "probe", result: .failure(original))])
    let store = catalogReadyFixture(AppStore(client: ScriptedBackend([]), preparation: VideoPreparationService(backend: backend)))
    await store.prepare([URL(fileURLWithPath: "/tmp/合成素材-100%.mp4")])?.value
    let failure = try #require(store.failure)
    #expect(failure.message == "合成素材-100%.mp4: Technical probe failure")
    let detail = try #require(failure.localizedDetail)
    #expect(detail.contains("合成素材-100%.mp4") && detail.contains("3840×2160"))
    #expect(!detail.contains("Technical probe failure") && !detail.contains("Legacy fallback"))
    #expect(!store.editorPresented && store.drafts.isEmpty)
}

@Test @MainActor func bothAnalysisModesDisplayStructuredUserReasons() async throws {
    for kind in [DraftAnalysisKind.frames, .loop] {
        let original = BackendFailure(code: "validation_failed", message: "Technical analysis failure",
                                      detail: "Legacy fallback",
                                      detailKey: "backend.detail.interpolation_dimensions",
                                      detailArguments: ["width": "3840", "height": "2160"])
        let command = kind == .frames ? "diagnose" : "loop_analysis"
        let backend = ScriptedBackend([.init(command: command, result: .failure(original))])
        let store = catalogReadyFixture(AppStore(client: ScriptedBackend([]), preparation: VideoPreparationService(backend: backend)))
        let draft = VideoDraft(url: URL(fileURLWithPath: "/tmp/analysis-only.mp4"), duration: 6, width: 3840, height: 2160)
        store.drafts = [draft]; store.editorPresented = true
        if kind == .frames { await store.analyzeFrames(draftID: draft.id)?.value }
        else { await store.analyzeLoop(draftID: draft.id)?.value }
        let result = try #require(store.drafts.first)
        let message = try #require(kind == .frames ? result.frameAnalysisMessage : result.loopAnalysisMessage)
        #expect(message.contains("3840×2160"))
        #expect(!message.contains("Legacy fallback") && !message.contains("Technical analysis failure"))
        #expect(result.edit == draft.edit && !store.isAnalysisBusy)
    }
}

private func driftedItem(_ id: String) throws -> WallpaperItem {
    let value: [String: Any] = ["id": id, "name": "漂移的壁纸", "thumbnail_path": NSNull(),
                               "video_path": "/tmp/managed-only-\(id).mov", "resource_state": "ready",
                               "selection": "not_selected", "can_delete": false, "delete_block_reason": "unsafe_entry",
                               "can_rename": true, "ownership_changed": true,
                               "storage": ["video_bytes": 52428800, "thumbnail_bytes": 68034, "reclaimable_bytes": 52496834]]
    return try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: value))
}

private func adoption(_ id: String, status: String) throws -> BackendEvent {
    try event(["version": 1, "type": "result", "command": "adopt", "status": status, "asset_id": id,
               "plan_token": status == "planned" ? "adopt-token" : NSNull(),
               "recorded": ["video_bytes": 41943040, "thumbnail_bytes": 68034],
               "current": ["video_bytes": 52428800, "thumbnail_bytes": 68034], "changed": true])
}

@Test(.timeLimit(.minutes(1))) @MainActor func ownershipAdoptionPreviewsThenConfirmsWithTheReviewedTokenAndRefreshes() async throws {
    let drifted = try driftedItem("drifted")
    let restored = try item("drifted", name: "漂移的壁纸")
    let backend = ScriptedBackend([
        .init(command: "adopt", result: .success(try adoption("drifted", status: "planned"))),
        .init(command: "adopt", result: .success(try adoption("drifted", status: "adopted"))),
        .init(command: "list", result: .success(try listing([restored])))
    ])
    let store = catalogReadyFixture(AppStore(client: backend))
    store.items = [drifted]
    #expect(drifted.ownershipChanged && !drifted.canDelete && store.canConfirmOwnership(drifted))
    await store.prepareAdoption(drifted)?.value
    #expect(store.adoptCandidate?.id == "drifted")
    #expect(store.adoptPlan?.planToken == "adopt-token")
    #expect(store.adoptionConfirmationMessage.contains("漂移的壁纸"))
    #expect(!store.operationActive)
    await store.confirmAdoption()?.value
    #expect(store.adoptCandidate == nil && store.adoptPlan == nil)
    #expect(store.items.first?.ownershipChanged == false && store.items.first?.canDelete == true)
    #expect(store.notice != nil && store.failure == nil)
    let calls = await backend.recordedCalls()
    #expect(calls == [["adopt-lockscreen-ownership", "drifted", "--dry-run", "--json"],
                      ["adopt-lockscreen-ownership", "drifted", "--plan-token", "adopt-token", "--json"],
                      ["list-lockscreen-wallpapers", "--json"]])
}

@Test(.timeLimit(.minutes(1))) @MainActor func ownershipAdoptionNeverStartsForVerifiedItemsOrWhileBusy() async throws {
    let backend = ScriptedBackend([])
    let store = catalogReadyFixture(AppStore(client: backend))
    let verified = try item("verified")
    store.items = [verified]
    #expect(!store.canConfirmOwnership(verified))
    #expect(store.prepareAdoption(verified) == nil)
    #expect(store.confirmAdoption() == nil)
    let drifted = try driftedItem("drifted")
    store.items = [drifted]
    store.operationActive = true
    #expect(!store.canConfirmOwnership(drifted))
    #expect(store.prepareAdoption(drifted) == nil)
    #expect(await backend.recordedCalls().isEmpty)
}

@Test @MainActor func confirmationRefusesSourceReplacementEvenAtSamePathAndDuration() async throws {
    let video = URL(fileURLWithPath: "/tmp/source-replaced.mov")
    func probe() throws -> BackendEvent {
        try event(["version": 1, "type": "result", "command": "probe", "input_path": video.path, "duration_seconds": 6,
                   "track_start_seconds": 0, "display_width": 640, "display_height": 360,
                   "source_id": "source", "variant_id": "same", "exists": false, "source_token": UUID().uuidString])
    }
    let backend = ScriptedBackend([.init(command: "probe", result: .success(try probe())),
                                   .init(command: "probe", result: .success(try probe()))])
    let store = catalogReadyFixture(AppStore(client: backend))
    await store.prepare([video])?.value
    await store.confirmDrafts()?.value
    #expect(store.editorPresented && store.queue.jobs.isEmpty)
    #expect(store.failure?.detailKey == "backend.detail.source_changed")
    #expect(await backend.recordedCalls().count == 2)
}

@Test(.timeLimit(.minutes(1))) @MainActor func modelStatusRefreshDrainsProbesAndIsolatesMissingDrafts() async throws {
    let gate = AsyncGate()
    let token = UUID().uuidString
    let reply = try event(["version": 1, "type": "result", "command": "probe", "input_path": "/tmp/second.mov",
        "duration_seconds": 6, "track_start_seconds": 0, "width": 1920, "height": 1080, "display_width": 1920, "display_height": 1080,
        "source_id": "source", "variant_id": "variant", "exists": false, "source_token": token,
        "super_resolution": ["available": ["quality-2x"], "model": "ready", "model_width": 1920, "model_height": 1080],
        "output": ["width": 1920, "height": 1080, "display_width": 1920, "display_height": 1080, "bitrate_bps": 30_000_000]])
    for quitting in [false, true] {
        var replies = 0
        let backend = ScriptedBackend([
            .init(command: "probe", result: .failure(BackendFailure(code: "invalid_input", message: "Missing file"))),
            .init(command: "probe", result: .success(reply), gate: quitting ? gate : nil)
        ])
        let store = catalogReadyFixture(AppStore(client: backend, completeDeferredQuit: { replies += 1 }))
        store.editorPresented = true
        store.drafts = ["first", "second"].map { name in
            VideoDraft(url: URL(fileURLWithPath: "/tmp/" + name + ".mov"), duration: 6, width: 1920, height: 1080,
                       encodedWidth: 1920, encodedHeight: 1080, sourceToken: token, resolutionSupport: .init(model: .downloading))
        }
        let task = try #require(store.requestSuperResolutionModel(for: store.drafts[1].id))
        await backend.waitForCalls(2)
        if quitting {
            #expect(store.isPreparing)
            store.requestQuitAfterCurrent()
            store.finishDeferredQuit()
            #expect(replies == 0)
            await gate.release()
        }
        await task.value
        #expect(!store.isPreparing && !store.downloadingModel)
        #expect(replies == (quitting ? 1 : 0))
        #expect(store.drafts[1].resolutionSupport.model == (quitting ? .downloading : .ready))
        if !quitting { #expect(store.failure?.message == "Missing file") }
        #expect(store.queue.jobs.isEmpty)
    }
}

@Test @MainActor func retryValidatesIdentityAndRunsOnlyTheFailedItemOfAPausedQueue() async throws {
    let token = "157100A4-8809-46C2-BADD-7C658A38FE90"
    let draft = VideoDraft(url: URL(fileURLWithPath: "/tmp/fixture.mov"), duration: 6, width: 1920, height: 1080,
                           nominalFps: 24, sourceToken: token)
    for scenario in ["retry", "different-source", "different-variant", "skip"] {
        let probe = try event(["version": 1, "type": "result", "command": "probe",
            "input_path": draft.url.path, "duration_seconds": 6, "track_start_seconds": 0,
            "display_width": 1920, "display_height": 1080, "nominal_fps": 24, "output_fps": 16,
            "source_id": "source", "variant_id": scenario == "different-variant" ? "replaced" : "first",
            "exists": scenario == "skip", "source_token": scenario == "different-source" ? UUID().uuidString : token])
        let backend = ScriptedBackend([
            .init(command: "probe", result: .success(probe)),
            .init(command: "install", result: .success(try install("first", status: scenario == "skip" ? "skipped" : "imported"))),
            .init(command: "list", result: .success(try listing([item("first")])))
        ])
        let store = catalogReadyFixture(AppStore(client: backend))
        var first = ImportJob(draft: draft, variantID: "first")
        first.status = .failed("Previous failure")
        let firstID = first.id
        store.queue.jobs = [first,job("other")]
        store.queue.paused = true
        let task = try #require(store.retryImport(id: firstID))
        #expect(store.retryImport(id: firstID) == nil)
        await task.value
        let calls = await backend.recordedCalls()
        if scenario.hasPrefix("different") {
            #expect(calls.count == 1 && store.queue.jobs[0].id == firstID)
            #expect(store.failure?.detailKey == "backend.detail.source_changed")
        } else {
            #expect(calls.map { $0[0] } == ["probe-lockscreen-video", "install-live-lockscreen", "list-lockscreen-wallpapers"])
            #expect(calls[1].contains(token) && calls[1].contains("skip"))
            #expect(store.queue.jobs[0].status == (scenario == "skip" ? .skipped : .imported))
            #expect(store.queue.jobs[0].id != firstID && store.retryImport(id: firstID) == nil)
            #expect(store.queue.jobs[0].estimate?.summary.contains("16 fps") == true)
        }
        #expect(store.queue.paused && store.queue.jobs[1].status == .waiting)
        #expect(store.retryingJobID == nil && !store.operationActive)
    }
}

@Test @MainActor func briefReadContentionDoesNotPresentRecoveryOrRepeatTheWrite() async throws {
    let backend = ScriptedBackend([
        .init(command: "install", result: .success(try install("first"))),
        .init(command: "list", result: .failure(BackendFailure(code: "busy", message: "Writer is committing."))),
        .init(command: "list", result: .success(try listing([item("first")])))
    ])
    let store = catalogReadyFixture(AppStore(client: backend))
    store.queue.append(job("first"))
    await store.runQueue()?.value
    #expect(store.libraryRefreshFailure == nil && store.backendState == "ready")
    #expect(store.queue.jobs[0].status == .imported)
    #expect(await backend.recordedCalls().map { $0[0] } == ["install-live-lockscreen", "list-lockscreen-wallpapers", "list-lockscreen-wallpapers"])
}

@Test @MainActor func reloadWarningPreservesSuccessAndNeverResubmitsTheImport() async throws {
    let result = try event(["version": 1, "type": "result", "command": "install", "asset_id": "first",
                            "status": "imported", "reload_warning": "Synthetic system refresh failure"])
    let backend = ScriptedBackend([.init(command: "install", result: .success(result)),
                                   .init(command: "list", result: .success(try listing([item("first")])))])
    let store = catalogReadyFixture(AppStore(client: backend))
    store.queue.append(job("first"))
    await store.runQueue()?.value
    let completed = try #require(store.queue.jobs.first)
    #expect(completed.status == .imported && completed.summary == L10n.text("ui.notice.reload_warning"))
    #expect(store.notice != nil && store.failure == nil && store.retryImport(id: completed.id) == nil)
    #expect(await backend.recordedCalls().count == 2)
}

@Test @MainActor func queueRecoveryRechecksSourceBeforeStartingAnyInstall() async throws {
    let suite = "local.checkpoint.changed.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var queue = ImportQueue()
    let draft = VideoDraft(url: URL(fileURLWithPath: "/synthetic/changed.mov"), duration: 10, width: 1280, height: 720,
                           nominalFps: 24, sourceToken: UUID().uuidString)
    let variant = UUID().uuidString
    queue.append(ImportJob(draft: draft, variantID: variant))
    try QueueCheckpoint.save(queue, in: defaults)
    let probe = try event(["version": 1, "type": "result", "command": "probe", "duration_seconds": 10,
                           "input_path": draft.url.path, "source_id": variant, "variant_id": variant, "exists": false,
                           "display_width": 1280, "display_height": 720, "track_start_seconds": 0, "source_token": UUID().uuidString])
    let list = try listing([])
    let backend = ScriptedBackend([.init(command: "list", result: .success(list)),
                                   .init(command: "probe", result: .success(probe)),
                                   .init(command: "list", result: .success(list))])
    let store = AppStore(client: backend, preferences: defaults)
    let resume = try #require(store.resumeQueue())
    await resume.value
    let calls = await backend.recordedCalls()
    #expect(calls.compactMap(\.first) == [BackendCommand.list.executableArgument,
        BackendCommand.probe.executableArgument, BackendCommand.list.executableArgument])
    #expect(store.failure?.detailKey == "backend.detail.source_changed")
    #expect(defaults.data(forKey: QueueCheckpoint.key) == nil)
}
