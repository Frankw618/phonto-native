import AppKit
import OSLog
import PhontoCore
import UniformTypeIdentifiers
import VideoToolbox

extension AppStore {
    /// Model installation belongs to Apple. A sheet dismissal never enqueues
    /// an import or applies results to a different file at the same path.
    @discardableResult func requestSuperResolutionModel(
        for id: UUID, finishEditing: @escaping @MainActor () -> Bool = { true }
    ) -> Task<Void, Never>? {
        guard !downloadingModel, canEditDraft(id: id),
              let draft = drafts.first(where: { $0.id == id }),
              [.downloadRequired, .downloading].contains(draft.resolutionSupport.model),
              let width = draft.resolutionSupport.modelWidth ?? draft.encodedWidth.flatMap(Int.init(exactly:)),
              let height = draft.resolutionSupport.modelHeight ?? draft.encodedHeight.flatMap(Int.init(exactly:)) else { return nil }
        downloadingModel = true
        return Task {
            defer { downloadingModel = false }
            if draft.resolutionSupport.model == .downloadRequired {
                do { try await Self.fetchModel(width: width, height: height) }
                catch {
                    if canEditDraft(id: id) {
                        show(BackendFailure(code: "invalid_input", message: error.localizedDescription, detailKey: "backend.detail.sr_model"))
                    }
                    return
                }
            }
            // A status check never initiates a download. Only the subsequent
            // backend probes participate in the preparation/quit barrier.
            // The user may have resumed typing during the download. Check
            // again after AppKit delivers synchronous end-editing callbacks.
            guard canEditDraft(id: id), !Task.isCancelled else { return }
            guard finishEditing(), canEditDraft(id: id), !Task.isCancelled else { return }
            isPreparing = true
            preparationText = L10n.text("ui.preparation.checking")
            defer { isPreparing = false; finishDeferredQuit() }
            var firstProblem: Error?
            let pending = drafts.filter { [.downloadRequired, .downloading].contains($0.resolutionSupport.model) }
            for original in pending {
                guard !quitPending, !Task.isCancelled, editorPresented else { return }
                do {
                    let video = try await preparation.probe(original.url, edit: nil, endIsFullLength: true, processing: .init())
                    guard !quitPending, !Task.isCancelled, editorPresented,
                          let index = drafts.firstIndex(where: { $0.id == original.id }) else { continue }
                    try original.checkSource(video)
                    drafts[index].resolutionSupport = video.resolutionSupport
                } catch {
                    if firstProblem == nil { firstProblem = error }
                }
            }
            if let firstProblem, !quitPending, editorPresented { show(firstProblem) }
        }
    }

    private nonisolated static func fetchModel(width: Int, height: Int) async throws {
        guard let config = VTSuperResolutionScalerConfiguration(frameWidth: width, frameHeight: height, scaleFactor: 4,
            inputType: .video, usePrecomputedFlow: false, qualityPrioritization: .normal,
            revision: VTSuperResolutionScalerConfiguration.defaultRevision) else {
            throw BackendFailure(code: "invalid_input", message: "Apple super-resolution configuration unavailable.")
        }
        if config.configurationModelStatus == .downloadRequired { try await config.downloadConfigurationModel() }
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

    @discardableResult func prepare(_ urls: [URL], reprocessing: WallpaperItem? = nil) -> Task<Void, Never>? {
        guard canPrepareVideos else { return nil }
        let files = urls.filter { $0.isFileURL }
        guard !files.isEmpty else { return nil }
        isPreparing = true; failure = nil
        return Task {
            defer { finishDeferredQuit() }
            var values: [VideoDraft] = [], problems: [String] = [], problemDetails: [String] = []
            for (index, url) in files.enumerated() {
                guard !quitPending, !Task.isCancelled else { break }
                preparationText = L10n.format("ui.preparation.reading_file", index + 1, files.count, url.lastPathComponent)
                do {
                    let video = try await preparation.probe(url, edit: nil, endIsFullLength: true, processing: .init())
                    var draft = VideoDraft(url: url, duration: video.duration, width: video.displayWidth, height: video.displayHeight,
                                             trackStart: video.trackStart, nominalFps: video.nominalFps, averageFps: video.outputFps,
                                             encodedWidth: video.encodedWidth, encodedHeight: video.encodedHeight,
                                             sourceToken: video.sourceToken, resolutionSupport: video.resolutionSupport)
                    draft.hdrFormat = video.hdrFormat
                    if let previous = reprocessing {
                        let selected = url.resolvingSymlinksInPath()
                        guard !items.contains(where: { $0.videoPath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() == selected } ?? false }) else {
                            throw BackendFailure(code: "invalid_input", message: "Choose the original source.",
                                                 detailKey: "reprocess.original_required")
                        }
                        try draft.restoreProcessing(from: previous)
                    }
                    values.append(draft)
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
            if !values.isEmpty, !quitPending, !Task.isCancelled { drafts = values; editorPresented = true }
        }
    }

    @discardableResult func confirmDrafts() -> Task<Void, Never>? {
        guard !isPreparing, !quitPending, !isReordering, !isAnalysisBusy, !maintenancePresented else { return nil }
        guard catalogCompatibility.permitsActivation else { show(catalogCompatibility.failure); return nil }
        let confirmed = drafts
        guard !confirmed.isEmpty, confirmed.allSatisfy({ $0.supportsProcessing && $0.edit.isValid(duration: $0.duration) && !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return nil }
        isPreparing = true; preparationText = L10n.text("ui.preparation.checking")
        return Task {
            defer { isPreparing = false; finishDeferredQuit() }
            var newJobs: [ImportJob] = []
            do {
                for draft in confirmed {
                    guard !quitPending, !Task.isCancelled else { return }
                    let video = try await preparation.probe(draft.url, edit: draft.isUnedited ? nil : draft.edit,
                                                            endIsFullLength: draft.edit.end == draft.duration, processing: draft.processing)
                    try draft.checkSource(video)
                    if draft.priorWallpaperID == video.variantID {
                        throw BackendFailure(code: "invalid_input", message: "Choose a different recipe for a new version.",
                                             detailKey: "reprocess.same")
                    }
                    // Existence is advisory. Import revalidates resources before skipping.
                    newJobs.append(ImportJob(draft: draft, variantID: video.variantID, confirmedRate: video.outputFps))
                }
                guard !quitPending, !Task.isCancelled else { return }
                for job in newJobs { queue.append(job) }
                savePendingJobs()
                cancelAnalysis()
                editorPresented = false; drafts = []; page = .queue
                isPreparing = false
                runQueue()
            } catch { isPreparing = false; show(error) }
        }
    }

    @discardableResult func runQueue() -> Task<Void, Never>? {
        guard analysisKind != .comparison, !operationActive, !isReading, !quitPending, !isReordering, !maintenancePresented, !queue.paused, backendState == "ready", libraryRefreshFailure == nil, catalogCompatibility.permitsActivation, queue.pendingCount > 0 else { return nil }
        operationActive = true
        return Task { [self] in
            while !quitPending, let job = queue.beginNext() {
                let refreshed = await executeImport(job)
                if !refreshed || backendState != "ready" || !catalogCompatibility.permitsActivation { queue.paused = true; break }
            }
            operationActive = false
            finishDeferredQuit()
        }
    }

    private func executeImport(_ job: ImportJob) async -> Bool {
        logger.info("Starting an explicit native wallpaper import")
        let recheck = recoveredJobs.contains(job.id)
        let task = Task<BackendEvent, Error> { [self] in
            if recheck {
                let draft = job.draft
                let probe = try await preparation.probe(draft.url, edit: draft.isUnedited ? nil : draft.edit,
                                                        endIsFullLength: draft.edit.end == draft.duration, processing: draft.processing)
                try draft.checkSource(probe)
                guard probe.variantID == job.variantID else {
                    throw BackendFailure(code: "invalid_input", message: "Saved variant changed.", detailKey: "backend.detail.source_changed")
                }
            }
            try Task.checkCancellation()
            return try await client.run(BackendArguments.install(job.draft, expectedVariant: job.variantID), command: .install) { [weak self] event in
                await self?.setProgress(jobID: job.id, event: event)
            }
        }
        importTask = task
        do {
            let result = try await task.value
            guard result.assetID == job.variantID else {
                throw BackendFailure(code: "protocol_error", message: "The import result does not contain a valid state.")
            }
            let details = [result.tidy?.summary, result.reloadWarning == nil ? nil : L10n.text("ui.notice.reload_warning")]
                .compactMap { $0 }
            queue.finish(id: job.id, skipped: result.status == "skipped",
                         summary: details.isEmpty ? nil : details.joined(separator: " "))
            backupID = result.backupID
            recordCleanup(result)
        } catch {
            if cancellingJobID == job.id && (error is CancellationError || (error as? BackendFailure)?.code == "cancelled") {
                queue.cancel(id: job.id, running: true)
            } else {
                let issue = backendFailure(error)
                queue.finish(id: job.id, failure: issue); show(issue)
            }
        }
        importTask = nil; cancellingJobID = nil
        recoveredJobs.remove(job.id)
        savePendingJobs()
        // Publish each verified result before the next import starts.
        // A failed read must never turn a successful write into a retry.
        return await loadLibrary()
    }

    func canRetryImport(_ job: ImportJob) -> Bool {
        mayMutate && !editorPresented && !isAnalysisBusy && catalogCompatibility.permitsActivation && queue.canRetry(job)
    }

    @discardableResult func retryImport(id: UUID) -> Task<Void, Never>? {
        guard let job = queue.jobs.first(where: { $0.id == id }), canRetryImport(job) else { return nil }
        let draft = job.draft
        operationActive = true
        retryingJobID = id
        return Task {
            defer { retryingJobID = nil; operationActive = false; finishDeferredQuit() }
            do {
                let confirmed = try await preparation.probe(draft.url, edit: draft.isUnedited ? nil : draft.edit,
                    endIsFullLength: draft.edit.end == draft.duration, processing: draft.processing)
                guard !quitPending, !Task.isCancelled, let retry = try queue.beginRetry(id: id, confirmed: confirmed) else { return }
                retryingJobID = retry.id
                savePendingJobs()
                dismissFailure()
                let refreshed = await executeImport(retry)
                if !refreshed || backendState != "ready" || !catalogCompatibility.permitsActivation { queue.paused = true }
            } catch { show(error) }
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
            guard catalogCompatibility.permitsActivation else { show(catalogCompatibility.failure); return }
            queue.paused = false; failure = nil
            await runQueue()?.value
        }
    }

    func stopPending() {
        queue.clearPending()
        recoveredJobs.removeAll()
        savePendingJobs()
    }

    private func setProgress(jobID: UUID, event: BackendEvent) {
        queue.progress(id: jobID, stage: Self.progressStageNames[event.stage ?? ""] ?? L10n.text("ui.stage.processing"), fraction: event.fraction, phase: event.stage)
    }
    private static let progressStageNames = ["preparing": L10n.text("ui.stage.preparing"), "analyzing": L10n.text("ui.stage.analyzing"), "transcoding": L10n.text("ui.stage.transcoding"), "verifying": L10n.text("ui.stage.verifying"), "thumbnail": L10n.text("ui.stage.thumbnail"), "committing": L10n.text("ui.stage.committing"), "refreshing": L10n.text("ui.stage.refreshing")]
}
