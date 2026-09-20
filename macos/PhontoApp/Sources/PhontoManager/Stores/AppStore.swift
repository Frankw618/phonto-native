import AppKit
import Observation
import OSLog
import PhontoCore
import UniformTypeIdentifiers

enum LibraryPage: String, CaseIterable {
    case wallpapers, queue
    var title: String {
        switch self {
        case .wallpapers: L10n.text("ui.library.title")
        case .queue: L10n.text("ui.queue.title")
        }
    }
}
enum DraftAnalysisKind { case frames, loop }

@MainActor @Observable
final class AppStore {
    var items: [WallpaperItem] = []
    var search = ""
    private(set) var reorderDraft: [String]?
    private(set) var reorderDrag: ReorderDragPayload?
    var page = LibraryPage.wallpapers
    var queue = ImportQueue()
    var drafts: [VideoDraft] = []
    var editorPresented = false
    var isReading = false
    var isPreparing = false
    var preparationText = L10n.text("ui.preparation.reading")
    var operationActive = false
    var quitPending = false
    var backendState = "ready"
    var backupID: String?
    var failure: BackendFailure?
    var libraryRefreshFailure: BackendFailure?
    /// Whether the banners show their technical details; owned here so a new
    /// failure starts collapsed and tests can drive the expanded layout.
    var failureDetailsExpanded = false
    var refreshDetailsExpanded = false
    var notice: String?
    var previewItem: WallpaperItem?
    var deleteCandidate: WallpaperItem?
    /// A drifted entry whose ownership preview passed; the alert confirms with its token.
    var adoptCandidate: WallpaperItem?
    var adoptPlan: BackendEvent?
    var restoreCandidate: String?
    var renameCandidate: WallpaperItem?
    var renameText = ""
    var maintenancePresented = false
    var maintenanceUninstall = false
    var maintenanceRecover = false
    var maintenanceBusy = false
    var maintenanceReport: MaintenanceReport?
    var maintenanceFailure: BackendFailure?
    var maintenanceApp: UninstallAppSnapshot?
    var maintenanceMessage: String?
    var uninstallReadyToQuit = false
    /// Read-only frame analysis in flight for one draft; never blocks editing.
    var analyzingDraftID: UUID?
    var analysisFraction: Double?
    var analysisKind: DraftAnalysisKind?
    var isAnalysisFinishing = false
    @ObservationIgnored private var analysisRequestID: UUID?
    @ObservationIgnored private var analysisFlightID: UUID?
    @ObservationIgnored private var analysisTask: Task<Void, Never>?
    let client: any WallpaperBackend
    private let preparation: any VideoPreparing
    @ObservationIgnored private var deferredQuitResponded = false
    private let cancelDeferredQuit: @MainActor () -> Void
    private let completeDeferredQuit: @MainActor () -> Void
    private let logger = Logger(subsystem: "local.frank.phonto.manager", category: "Application")

    init(client: any WallpaperBackend = BackendClient.embedded(), preparation: (any VideoPreparing)? = nil,
         completeDeferredQuit: @escaping @MainActor () -> Void = { NSApp.reply(toApplicationShouldTerminate: true) },
         cancelDeferredQuit: @escaping @MainActor () -> Void = { NSApp.reply(toApplicationShouldTerminate: false) }) {
        self.client = client
        self.preparation = preparation ?? VideoPreparationService(backend: client)
        self.completeDeferredQuit = completeDeferredQuit
        self.cancelDeferredQuit = cancelDeferredQuit
    }

    func canEditDraft(id: UUID) -> Bool {
        editorPresented && !isPreparing && !quitPending && !maintenancePresented && drafts.contains { $0.id == id }
    }
    var canPrepareRestore: Bool {
        !operationActive && !isReading && !isPreparing && !isReordering && !quitPending && !maintenancePresented && backendState == "recovery_required" && backupID?.isEmpty == false
    }
    var canConfirmRestore: Bool { canPrepareRestore && restoreCandidate != nil && restoreCandidate == backupID }

    var filteredItems: [WallpaperItem] {
        isReordering ? orderedItems : search.isEmpty ? items : items.filter { $0.name.localizedCaseInsensitiveContains(search) }
    }
    private var backendIdle: Bool { !operationActive && !isReading && !isPreparing && backendState == "ready" && libraryRefreshFailure == nil && !quitPending && !maintenancePresented }
    var mayMutate: Bool { backendIdle && !isReordering }
    /// Preparation stays available during an import, but cannot overlap a reorder draft.
    var canPrepareVideos: Bool { !isPreparing && !editorPresented && !quitPending && !isReordering && !maintenancePresented && backendState == "ready" }

    @discardableResult func refresh() -> Task<Void, Never>? {
        guard !isReading, !operationActive, !maintenancePresented, !quitPending else { return nil }
        isReading = true
        return Task {
            let refreshed = await loadLibrary()
            isReading = false
            finishDeferredQuit()
            // Confirmation may have queued work while this read was in flight.
            // runQueue preserves intentional pauses and all mutation gates.
            if refreshed { await runQueue()?.value }
        }
    }

    @discardableResult func loadLibrary() async -> Bool {
        do {
            let result = try await client.run(BackendArguments.list, command: .list)
            guard let list = result.items, let state = result.backendState else {
                throw BackendFailure(code: "protocol_error", message: "The wallpaper list is missing required fields.")
            }
            items = list; backendState = state; backupID = result.backupID
            reconcileReorderDraft()
            libraryRefreshFailure = nil
            return true
        } catch {
            let value = backendFailure(error)
            backendState = ["recovery_required", "maintenance_required"].contains(value.code) ? value.code : "unavailable"
            libraryRefreshFailure = BackendFailure(code: "library_refresh_failed", message: value.message, backupID: value.backupID,
                                                   detail: value.detail, diagnostics: value.diagnostics,
                                                   detailKey: value.detailKey, detailArguments: value.detailArguments)
            if let id = value.backupID { backupID = id }
            if queue.pendingCount > 0 { queue.paused = true }
            logger.error("Library refresh failed: \(value.code, privacy: .public)")
            return false
        }
    }

    func pickVideos() {
        guard canPrepareVideos else { return }
        let panel = NSOpenPanel()
        panel.title = L10n.text("ui.common.add_video")
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.begin { [weak self] response in
            guard response == .OK else { return }
            Task { @MainActor in self?.prepare(panel.urls) }
        }
    }

    @discardableResult func prepare(_ urls: [URL]) -> Task<Void, Never>? {
        guard canPrepareVideos else { return nil }
        let files = urls.filter { $0.isFileURL }
        guard !files.isEmpty else { return nil }
        isPreparing = true; failure = nil
        return Task {
            defer { finishDeferredQuit() }
            var values: [VideoDraft] = [], problems: [String] = [], problemDetails: [String] = []
            for (index, url) in files.enumerated() {
                preparationText = L10n.format("ui.preparation.reading_file", index + 1, files.count, url.lastPathComponent)
                do {
                    let video = try await preparation.probe(url, edit: nil, endIsFullLength: true)
                    values.append(VideoDraft(url: url, duration: video.duration, width: video.displayWidth, height: video.displayHeight,
                                             trackStart: video.trackStart, nominalFps: video.nominalFps))
                } catch {
                    let failure = backendFailure(error)
                    problems.append("\(url.lastPathComponent): \(failure.message)")
                    problemDetails.append(L10n.format("ui.preparation.file_failure", url.lastPathComponent,
                                                      failure.localizedDetail ?? failure.userMessage))
                }
            }
            isPreparing = false
            if !problems.isEmpty {
                failure = BackendFailure(code: "invalid_input", message: problems.joined(separator: "\n"),
                                         detail: problemDetails.joined(separator: "\n"))
            }
            if !values.isEmpty, !quitPending { drafts = values; editorPresented = true }
        }
    }

    @discardableResult func confirmDrafts() -> Task<Void, Never>? {
        guard !isPreparing, !quitPending, !isReordering, !isAnalysisBusy, !maintenancePresented else { return nil }
        let confirmed = drafts
        guard !confirmed.isEmpty, confirmed.allSatisfy({ $0.edit.isValid(duration: $0.duration) && !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return nil }
        isPreparing = true; preparationText = L10n.text("ui.preparation.checking")
        return Task {
            defer { finishDeferredQuit() }
            var newJobs: [ImportJob] = []
            do {
                for draft in confirmed {
                    let video = try await preparation.probe(draft.url, edit: draft.isUnedited ? nil : draft.edit,
                                                            endIsFullLength: draft.edit.end == draft.duration, tidyFrames: draft.tidyFrames,
                                                            interpolateFps: draft.interpolateFps)
                    // Existence is advisory. Import revalidates resources before skipping.
                    newJobs.append(ImportJob(draft: draft, variantID: video.variantID))
                }
                for job in newJobs { queue.append(job) }
                cancelAnalysis()
                editorPresented = false; drafts = []; page = .queue
                isPreparing = false
                runQueue()
            } catch { isPreparing = false; show(error) }
        }
    }

    @discardableResult func runQueue() -> Task<Void, Never>? {
        guard !operationActive, !isReading, !quitPending, !isReordering, !maintenancePresented, !queue.paused, backendState == "ready", libraryRefreshFailure == nil, queue.pendingCount > 0 else { return nil }
        operationActive = true
        return Task { [self] in
            while !quitPending, let job = queue.beginNext() {
                logger.info("Starting an explicit native wallpaper import")
                do {
                    let result = try await client.run(BackendArguments.install(job.draft), command: .install) { [weak self] event in
                        await self?.setProgress(jobID: job.id, event: event)
                    }
                    guard result.assetID == job.variantID else {
                        throw BackendFailure(code: "protocol_error", message: "The import result does not contain a valid state.")
                    }
                    queue.finish(id: job.id, skipped: result.status == "skipped", summary: result.tidy?.summary)
                    backupID = result.backupID
                    recordCleanup(result)
                } catch {
                    let error = backendFailure(error)
                    queue.finish(id: job.id, failure: error); show(error)
                }
                // Publish each verified result before the next import starts.
                // A failed read must never turn a successful write into a retry.
                let refreshed = await loadLibrary()
                if !refreshed || backendState != "ready" { queue.paused = true; break }
            }
            operationActive = false
            finishDeferredQuit()
        }
    }

    @discardableResult func resumeQueue() -> Task<Void, Never>? {
        guard !operationActive, !isReading, !quitPending, !isReordering, !maintenancePresented else { return nil }
        isReading = true
        return Task {
            let refreshed = await loadLibrary()
            isReading = false
            finishDeferredQuit()
            guard refreshed, backendState == "ready" else { return }
            queue.paused = false; failure = nil
            await runQueue()?.value
        }
    }

    func stopPending() { queue.clearPending() }

    var isAnalysisBusy: Bool { analyzingDraftID != nil || isAnalysisFinishing }
    func canAnalyzeDraft(id: UUID) -> Bool { canEditDraft(id: id) && !isAnalysisBusy }
    func canAnalyzeLoop(id: UUID) -> Bool {
        canAnalyzeDraft(id: id) && drafts.first(where: { $0.id == id }).map {
            $0.edit.isValid(duration: $0.duration) && $0.edit.end - $0.edit.start >= 2
        } == true
    }

    /// Decodes the full source once. Both analysis modes share one completion
    /// barrier so cancellation cannot start another decoder over the old one.
    @discardableResult func analyzeFrames(draftID: UUID) -> Task<Void, Never>? {
        guard canAnalyzeDraft(id: draftID), let index = drafts.firstIndex(where: { $0.id == draftID }) else { return nil }
        let url = drafts[index].url, requestID = beginAnalysis(draftID: draftID, kind: .frames)
        drafts[index].frameAnalysisMessage = nil
        return startAnalysisTask(requestID: requestID, draftID: draftID, operation: {
            try await self.preparation.analyze(url, progress: { fraction in
                await self.setAnalysisProgress(fraction, requestID: requestID, draftID: draftID)
            })
        }, publish: { outcome, index in
            switch outcome {
            case .success(let analysis): self.drafts[index].frameAnalysis = analysis
            case .failure(let error): self.drafts[index].frameAnalysisMessage = self.analysisFailureMessage(.frames, error)
            }
        })
    }

    @discardableResult func analyzeLoop(draftID: UUID) -> Task<Void, Never>? {
        guard canAnalyzeLoop(id: draftID), let index = drafts.firstIndex(where: { $0.id == draftID }) else { return nil }
        let url = drafts[index].url, settings = drafts[index].loopSearchSettings
        let requestID = beginAnalysis(draftID: draftID, kind: .loop)
        drafts[index].loopAnalysis = nil; drafts[index].loopAnalysisMessage = nil; drafts[index].loopAnalysisSettings = nil
        drafts[index].appliedLoopCandidate = nil
        return startAnalysisTask(requestID: requestID, draftID: draftID, operation: {
            try await self.preparation.analyzeLoop(url, edit: settings.edit, tidyFrames: settings.tidyFrames,
                                                 interpolateFps: settings.interpolateFps, progress: { fraction in
                await self.setAnalysisProgress(fraction, requestID: requestID, draftID: draftID, settings: settings)
            })
        }, publish: { outcome, index in
            guard self.drafts[index].loopSearchSettings == settings else { return }
            switch outcome {
            case .success(let analysis):
                self.drafts[index].loopAnalysis = analysis; self.drafts[index].loopAnalysisSettings = settings
            case .failure(let error): self.drafts[index].loopAnalysisMessage = self.analysisFailureMessage(.loop, error)
            }
        })
    }

    private func startAnalysisTask<Analysis: Sendable>(
        requestID: UUID, draftID: UUID,
        operation: @escaping @MainActor () async throws -> Analysis,
        publish: @escaping @MainActor (Result<Analysis, Error>, Int) -> Void
    ) -> Task<Void, Never> {
        let task = Task { [self] in
            guard analysisRequestID == requestID else {
                _ = endAnalysis(requestID: requestID, draftID: draftID)
                return
            }
            let outcome: Result<Analysis, Error>
            do { outcome = .success(try await operation()) }
            catch { outcome = .failure(error) }
            let shouldPublish = endAnalysis(requestID: requestID, draftID: draftID)
            guard shouldPublish, let index = drafts.firstIndex(where: { $0.id == draftID }) else { return }
            publish(outcome, index)
        }
        analysisTask = task
        return task
    }

    /// All editor writes pass here, including public native playback/trim
    /// callbacks. A search result belongs to the settings it was measured with.
    func updateDraft(_ value: VideoDraft) {
        guard editorPresented, let index = drafts.firstIndex(where: { $0.id == value.id }) else { return }
        var updated = value
        if drafts[index].loopSearchSettings != value.loopSearchSettings {
            updated.loopAnalysis = nil; updated.loopAnalysisSettings = nil; updated.loopAnalysisMessage = nil
            updated.appliedLoopCandidate = nil
            if analyzingDraftID == value.id && analysisKind == .loop { cancelAnalysis() }
        }
        drafts[index] = updated
    }

    func applyLoopCandidate(_ candidate: LoopCandidate, draftID: UUID) {
        guard canEditDraft(id: draftID), !isAnalysisBusy,
              let index = drafts.firstIndex(where: { $0.id == draftID }) else { return }
        let draft = drafts[index]
        guard draft.loopAnalysisIsCurrent,
              draft.loopAnalysis?.candidates.contains(candidate) == true,
              candidate.isValid(duration: draft.duration) else { return }
        var updated = draft
        updated.edit.start = candidate.startSeconds; updated.edit.end = candidate.endSeconds
        updated.appliedLoopCandidate = candidate
        drafts[index] = updated
    }

    /// Invalidate observation immediately, but retain the task until the helper
    /// naturally exits. BackendClient still drains output and owns its result.
    func cancelAnalysis() {
        analysisRequestID = nil
        analysisTask?.cancel()
        analyzingDraftID = nil; analysisKind = nil; analysisFraction = nil
        isAnalysisFinishing = analysisFlightID != nil
    }

    private func beginAnalysis(draftID: UUID, kind: DraftAnalysisKind) -> UUID {
        let id = UUID()
        analysisRequestID = id; analysisFlightID = id
        analyzingDraftID = draftID; analysisKind = kind; analysisFraction = nil; isAnalysisFinishing = false
        return id
    }

    private func setAnalysisProgress(_ fraction: Double, requestID: UUID, draftID: UUID, settings: LoopSearchSettings? = nil) {
        guard analysisRequestID == requestID, analyzingDraftID == draftID, fraction.isFinite,
              editorPresented, let draft = drafts.first(where: { $0.id == draftID }),
              settings == nil || draft.loopSearchSettings == settings else { return }
        analysisFraction = min(1, max(0, fraction))
    }

    private func endAnalysis(requestID: UUID, draftID: UUID) -> Bool {
        guard analysisFlightID == requestID else { return false }
        let publish = analysisRequestID == requestID && analyzingDraftID == draftID && editorPresented
        analysisFlightID = nil; analysisRequestID = nil; analysisTask = nil
        analyzingDraftID = nil; analysisKind = nil; analysisFraction = nil; isAnalysisFinishing = false
        finishDeferredQuit()
        return publish
    }

    private func analysisFailureMessage(_ kind: DraftAnalysisKind, _ error: Error) -> String {
        let failure = backendFailure(error)
        let key = kind == .frames ? "ui.analysis.frames_failure" : "ui.analysis.loop_failure"
        return L10n.format(key, failure.localizedDetail ?? failure.userMessage)
    }

    func delete(_ item: WallpaperItem) {
        guard mayMutate else { return }
        guard item.canDelete, item.selection == "not_selected" else {
            failure = BackendFailure(code: item.selection == "selected" ? "in_use" : "selection_unknown", message: "This wallpaper cannot be deleted at this time.",
                                     detail: item.selection == "selected" ? item.usageGuidance : nil)
            return
        }
        operationActive = true; deleteCandidate = nil
        if previewItem?.id == item.id { previewItem = nil }
        Task {
            do {
                let result = try await client.run(BackendArguments.remove(id: item.id), command: .remove)
                guard result.status == "removed" else { throw BackendFailure(code: "protocol_error", message: "The remove operation did not return a completed state.") }
                backupID = result.backupID; notice = L10n.text("ui.notice.deleted")
                recordCleanup(result)
            } catch { show(error) }
            await loadLibrary()
            operationActive = false
            finishDeferredQuit()
            runQueue()
        }
    }

    func beginRename(_ item: WallpaperItem) {
        guard mayMutate, item.canRename else { return }
        renameText = item.name
        renameCandidate = item
    }

    @discardableResult func confirmRename() -> Task<Void, Never>? {
        guard let item = renameCandidate, mayMutate, item.canRename else { return nil }
        let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            show(BackendFailure(code: "invalid_name", message: "The display name must not be empty."))
            return nil
        }
        operationActive = true; renameCandidate = nil
        return Task {
            do {
                let result = try await client.run(BackendArguments.rename(id: item.id, name: name), command: .rename)
                guard ["renamed", "unchanged"].contains(result.status ?? ""), result.assetID == item.id else {
                    throw BackendFailure(code: "protocol_error", message: "The rename operation did not return a valid item state.")
                }
                backupID = result.backupID
                notice = result.status == "unchanged" ? L10n.text("ui.notice.name_unchanged") : L10n.text("ui.notice.name_updated")
                recordCleanup(result)
            } catch { show(error) }
            await loadLibrary()
            operationActive = false
            finishDeferredQuit()
            runQueue()
        }
    }

    func requestQuitAfterCurrent() { beginDeferredQuit(cancelPendingJobs: true) }

    private func beginDeferredQuit(cancelPendingJobs: Bool) {
        guard !quitPending else { return }
        deferredQuitResponded = false
        quitPending = true
        if cancelPendingJobs { queue.clearPending() }
        // Read-only helpers also own a completion barrier. Stop observing now,
        // then wait for their natural exit and drained terminal response.
        cancelAnalysis()
    }

    @discardableResult func prepareRestore() -> Task<Void, Never>? {
        guard canPrepareRestore, let id = backupID else { return nil }
        operationActive = true
        return Task {
            do {
                let result = try await client.run(BackendArguments.restore(id: id, dryRun: true), command: .restore)
                guard result.status == "planned", result.backupID == id else {
                    throw BackendFailure(code: "protocol_error", message: "The restore preflight did not confirm this backup.")
                }
                if !quitPending { restoreCandidate = id }
            } catch { show(error) }
            operationActive = false
            finishDeferredQuit()
        }
    }

    @discardableResult func confirmRestore() -> Task<Void, Never>? {
        guard canConfirmRestore, let id = restoreCandidate else { return nil }
        restoreCandidate = nil; operationActive = true; queue.paused = true
        return Task {
            do {
                let result = try await client.run(BackendArguments.restore(id: id, dryRun: false), command: .restore)
                guard result.status == "restored", (result.restoredID ?? result.backupID) == id else {
                    throw BackendFailure(code: "protocol_error", message: "The restore operation did not return a completed state.")
                }
                failure = nil
                notice = L10n.text("ui.notice.restored")
                recordCleanup(result)
            } catch { show(error) }
            await loadLibrary()
            operationActive = false
            finishDeferredQuit()
        }
    }

    /// Ownership confirmation is the only path out of a drifted receipt. It is
    /// offered solely for entries the helper marked, and never while another
    /// mutation, read, or review holds the library.
    func canConfirmOwnership(_ item: WallpaperItem) -> Bool {
        mayMutate && item.ownershipChanged && adoptCandidate == nil && items.contains { $0.id == item.id }
    }

    @discardableResult func prepareAdoption(_ item: WallpaperItem) -> Task<Void, Never>? {
        guard canConfirmOwnership(item) else { return nil }
        operationActive = true
        return Task {
            do {
                let plan = try await client.run(BackendArguments.adoptOwnership(id: item.id, dryRun: true), command: .adopt)
                guard plan.status == "planned", plan.assetID == item.id, plan.planToken?.isEmpty == false else {
                    throw BackendFailure(code: "protocol_error", message: "The ownership preview did not return a confirmation token.")
                }
                if !quitPending { adoptPlan = plan; adoptCandidate = item }
            } catch { show(error) }
            operationActive = false
            finishDeferredQuit()
        }
    }

    var adoptionConfirmationMessage: String {
        guard let item = adoptCandidate else { return "" }
        let recorded = adoptPlan?.ownershipRecorded.map { ManagedStorage.format($0.totalBytes) } ?? L10n.text("ui.common.size_unknown")
        let current = adoptPlan?.ownershipCurrent.map { ManagedStorage.format($0.totalBytes) } ?? L10n.text("ui.common.size_unknown")
        return L10n.format("ui.library.adopt_confirmation", item.name, recorded, current)
    }

    func cancelAdoption() { adoptCandidate = nil; adoptPlan = nil }

    @discardableResult func confirmAdoption() -> Task<Void, Never>? {
        guard let item = adoptCandidate, let token = adoptPlan?.planToken, !token.isEmpty, mayMutate else { return nil }
        adoptCandidate = nil; adoptPlan = nil; operationActive = true
        return Task {
            do {
                let result = try await client.run(BackendArguments.adoptOwnership(id: item.id, dryRun: false, planToken: token), command: .adopt)
                guard result.status == "adopted", result.assetID == item.id else {
                    throw BackendFailure(code: "protocol_error", message: "The ownership confirmation did not return a completed state.")
                }
                notice = L10n.text("ui.notice.ownership_confirmed")
            } catch { show(error) }
            await loadLibrary()
            operationActive = false
            finishDeferredQuit()
            runQueue()
        }
    }

    func finishDeferredQuit() {
        if quitPending && !operationActive && !isPreparing && !isReading && !maintenanceBusy && analysisFlightID == nil && !deferredQuitResponded {
            deferredQuitResponded = true
            logger.info("Native wallpaper task ended; completing requested quit")
            completeDeferredQuit()
        }
    }

    func openSystemWallpaper() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }
    func openBackups() {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Phonto/backups")
        NSWorkspace.shared.open(url)
    }
    func dismissFailure() { failure = nil; failureDetailsExpanded = false }
    func show(_ error: Error) {
        let value = backendFailure(error); failure = value; failureDetailsExpanded = false
        logger.error("Wallpaper operation error: \(value.code, privacy: .public): \(value.message, privacy: .public)")
        if let detail = value.detail { logger.error("Reason: \(detail, privacy: .public)") }
        if let diagnostics = value.diagnostics { logger.error("Helper diagnostics: \(diagnostics, privacy: .public)") }
        if let id = value.backupID { backupID = id }
        if value.pausesQueue { queue.paused = true }
        if value.code == "recovery_required" { backendState = "recovery_required"; queue.paused = true }
        if value.code == "maintenance_required" { backendState = "maintenance_required"; queue.paused = true }
        if value.code == "helper_missing" { backendState = "unavailable" }
    }
    private func backendFailure(_ error: Error) -> BackendFailure {
        error as? BackendFailure ?? BackendFailure(code: "internal_error", message: error.localizedDescription)
    }
    private func setProgress(jobID: UUID, event: BackendEvent) {
        let names = ["preparing": L10n.text("ui.stage.preparing"), "analyzing": L10n.text("ui.stage.analyzing"), "transcoding": L10n.text("ui.stage.transcoding"), "verifying": L10n.text("ui.stage.verifying"), "thumbnail": L10n.text("ui.stage.thumbnail"), "committing": L10n.text("ui.stage.committing"), "refreshing": L10n.text("ui.stage.refreshing")]
        queue.progress(id: jobID, stage: names[event.stage ?? ""] ?? L10n.text("ui.stage.processing"), fraction: event.fraction)
    }
}


extension AppStore {
    var isReordering: Bool { reorderDraft != nil }
    var reorderDirty: Bool { reorderDraft.map { $0 != items.map(\.id) } ?? false }
    var canBeginReorder: Bool {
        mayMutate && items.count > 1 && !editorPresented && previewItem == nil &&
        renameCandidate == nil && deleteCandidate == nil && restoreCandidate == nil && adoptCandidate == nil
    }
    var canSaveReorder: Bool { isReordering && backendIdle }
    var orderedItems: [WallpaperItem] {
        guard let reorderDraft else { return items }
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        return reorderDraft.compactMap { byID[$0] }
    }

    @discardableResult func beginReorder() -> Bool {
        guard canBeginReorder else { return false }
        search = ""; page = .wallpapers; reorderDraft = items.map(\.id)
        // The mode gates runQueue without changing the user's pause preference.
        return true
    }

    func moveReorderItem(id: String, before target: String?) {
        guard canSaveReorder, var draft = reorderDraft, let index = draft.firstIndex(of: id),
              target != id, target == nil || draft.contains(target!) else { return }
        draft.remove(at: index)
        if let target, let destination = draft.firstIndex(of: target) { draft.insert(id, at: destination) }
        else { draft.append(id) }
        if draft != reorderDraft { reorderDraft = draft }
    }

    /// Payload providers are queried during layout/accessibility prefetch too.
    /// Offering a payload must never create a draft or change queue gates.
    func offeredReorderDrag(id: String, token: UUID) -> ReorderDragPayload? {
        guard (canBeginReorder || canSaveReorder), items.contains(where: { $0.id == id }) else { return nil }
        return ReorderDragPayload(id: id, token: token)
    }

    @discardableResult func activateReorderDrag(_ payload: ReorderDragPayload) -> Bool {
        guard items.contains(where: { $0.id == payload.id }) else { return false }
        if !isReordering, !beginReorder() { return false }
        guard canSaveReorder, reorderDraft?.contains(payload.id) == true else { return false }
        if reorderDrag != payload { reorderDrag = payload }
        return true
    }

    func beginReorderDrag(id: String) -> ReorderDragPayload? {
        guard let payload = offeredReorderDrag(id: id, token: UUID()), activateReorderDrag(payload) else { return nil }
        return payload
    }

    func acceptsReorderDrag(_ payload: ReorderDragPayload) -> Bool {
        canSaveReorder && payload == reorderDrag && reorderDraft?.contains(payload.id) == true
    }

    @discardableResult func performReorderDrop(_ payload: ReorderDragPayload, before target: String?) -> Bool {
        guard acceptsReorderDrag(payload), target == nil || reorderDraft?.contains(target!) == true else { return false }
        moveReorderItem(id: payload.id, before: target)
        endReorderDrag(token: payload.token)
        return true
    }

    func endReorderDrag(token: UUID? = nil) {
        guard token == nil || reorderDrag?.token == token else { return }
        reorderDrag = nil
    }

    @discardableResult func cancelReorder(resumeQueue: Bool = true) -> Task<Void, Never>? {
        guard isReordering, !operationActive, !quitPending else { return nil }
        reorderDraft = nil; endReorderDrag()
        return resumeQueue ? runQueue() : nil
    }

    @discardableResult func confirmReorder(quitAfterSaving: Bool = false) -> Task<Void, Never>? {
        guard canSaveReorder, let ids = reorderDraft else { return nil }
        guard reorderDirty else { return cancelReorder(resumeQueue: !quitAfterSaving) }
        operationActive = true; endReorderDrag()
        if quitAfterSaving { beginDeferredQuit(cancelPendingJobs: false) }
        return Task {
            var saved = false
            do {
                let result = try await client.run(BackendArguments.reorder(ids: ids), command: .reorder)
                // Result validation occurs before the draft is discarded. A later
                // list failure must not offer to submit an already saved order.
                backupID = result.backupID
                notice = result.status == "unchanged" ? L10n.text("ui.notice.order_unchanged") : L10n.text("ui.notice.order_saved")
                recordCleanup(result)
                reorderDraft = nil
                saved = true
                if quitAfterSaving { queue.clearPending() }
                await loadLibrary()
            } catch {
                show(error)
                if quitPending, !deferredQuitResponded {
                    deferredQuitResponded = true; quitPending = false
                    cancelDeferredQuit()
                }
            }
            operationActive = false
            finishDeferredQuit()
            if saved { runQueue() }
        }
    }

    private func reconcileReorderDraft() {
        guard let draft = reorderDraft else { return }
        let ids = items.map(\.id), present = Set(ids), drafted = Set(draft)
        reorderDraft = draft.filter { present.contains($0) } + ids.filter { !drafted.contains($0) }
        if let reorderDrag, !present.contains(reorderDrag.id) { endReorderDrag() }
    }
}
