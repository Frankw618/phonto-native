import Foundation
import PhontoCore

extension AppStore {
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
            try await self.preparation.analyzeLoop(url, edit: settings.edit,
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

    @discardableResult
    func compareVideo(draftID: UUID, request: ComparisonRequest,
                      completion: @escaping @MainActor (Result<ComparisonSample, Error>) -> Void) -> Task<Void, Never>? {
        guard !operationActive, canAnalyzeDraft(id: draftID),
              let draft = drafts.first(where: { $0.id == draftID }),
              draft.sourceToken == request.sourceToken, draft.url == request.url,
              request.edit.start >= draft.edit.start, request.edit.end <= draft.edit.end else { return nil }
        let requestID = beginAnalysis(draftID: draftID, kind: .comparison)
        return startAnalysisTask(requestID: requestID, draftID: draftID, operation: {
            try await self.preparation.compare(request, progress: { fraction in
                await self.setAnalysisProgress(fraction, requestID: requestID, draftID: draftID)
            })
        }, publish: { outcome, _ in completion(outcome) })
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
        updated.adjustQualityForOutput()
        if drafts[index].loopSearchSettings != updated.loopSearchSettings {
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
}
