import Foundation

public enum JobStatus: Equatable, Sendable {
    case waiting, running, imported, skipped, failed(String), cancelled
}

public struct ImportJob: Identifiable, Sendable {
    public let id = UUID()
    public let draft: VideoDraft
    public let variantID: String
    public let estimate: OutputEstimate?
    public let confirmedRate: Double?
    public var status: JobStatus = .waiting
    public var stage = L10n.text("job.waiting")
    public var progress: Double?
    public private(set) var estimatedSecondsLeft: Int?
    public var committing = false
    public var canRestart: Bool {
        switch status {
        case .cancelled, .failed: true
        default: false
        }
    }
    private var timing: (start: Double, fraction: Double)?

    /// The progress stages use different scales. Only extrapolate within the
    /// main encode, never across a retry or a verification/commit boundary.
    mutating func measure(stage: String?, fraction: Double?, now: Double) {
        if stage == "committing" || stage == "refreshing" { committing = true }
        let analysis = draft.processing.interpolateFps == nil ? 0.0 : 0.3
        let firstPassEnd = analysis + (1 - analysis) * 0.93
        guard stage == "transcoding", let fraction, fraction.isFinite,
              now.isFinite, fraction >= analysis, fraction < firstPassEnd, !committing else {
            timing = nil; estimatedSecondsLeft = nil
            return
        }
        guard let start = timing, fraction >= start.fraction, now >= start.start else {
            timing = (now, fraction); estimatedSecondsLeft = nil; return
        }
        let advance = fraction - start.fraction
        let elapsed = now - start.start
        guard elapsed >= 2, advance >= 0.02 else { return }
        let estimate = elapsed * (firstPassEnd - fraction) / advance
        if estimate.isFinite && estimate > 0 && estimate < 7 * 86_400 {
            estimatedSecondsLeft = max(1, Int(estimate.rounded(.up)))
        }
    }
    /// The helper's own reason for a failure; the technical message when it has none.
    public var failureDetail: String?
    /// What the helper reports about a finished import, such as tidied frames.
    public var summary: String?
    public init(draft: VideoDraft, variantID: String, confirmedRate: Double? = nil) {
        self.draft = draft; self.variantID = variantID; self.confirmedRate = confirmedRate
        estimate = draft.estimatedOutput(confirmedRate: confirmedRate)
    }
}

public struct ImportQueue: Sendable {
    public var jobs: [ImportJob] = []
    public var paused = false
    private var runningIndex: Int?
    public init() {}
    public var hasRunning: Bool {
        if let runningIndex, jobs.indices.contains(runningIndex), jobs[runningIndex].status == .running { return true }
        return jobs.contains { $0.status == .running }
    }
    public var pendingCount: Int { jobs.reduce(0) { $0 + ($1.status == .waiting ? 1 : 0) } }
    public mutating func append(_ job: ImportJob) {
        var value = job
        if jobs.contains(where: {
            $0.variantID == job.variantID && $0.draft.sourceToken == job.draft.sourceToken &&
                [.waiting, .running].contains($0.status)
        }) {
            value.status = .skipped; value.stage = L10n.text("job.duplicate_queued")
        }
        jobs.append(value)
    }
    public mutating func beginNext() -> ImportJob? {
        guard !paused, !hasRunning, let index = jobs.firstIndex(where: { $0.status == .waiting }) else { return nil }
        return begin(at: index)
    }

    public func canRetry(_ job: ImportJob) -> Bool {
        guard job.canRestart, !hasRunning else { return false }
        return !jobs.contains {
            $0.variantID == job.variantID && $0.draft.sourceToken == job.draft.sourceToken &&
                ($0.status == .waiting || $0.status == .running)
        }
    }

    /// Retrying one row is an explicit request, independent of a paused tail.
    /// Assign a fresh ID so delayed progress from the old job cannot reach it.
    public mutating func beginRetry(id: UUID, confirmed: PreparedVideo) throws -> ImportJob? {
        guard let index = jobs.firstIndex(where: { $0.id == id }), canRetry(jobs[index]) else { return nil }
        let previous = jobs[index]
        try previous.draft.checkSource(confirmed)
        guard previous.variantID == confirmed.variantID else {
            throw BackendFailure(code: "invalid_input", message: "Confirmed output changed since the previous attempt.",
                                 detailKey: "backend.detail.source_changed")
        }
        if pendingCount == 0 { paused = false }
        jobs[index] = ImportJob(draft: previous.draft, variantID: previous.variantID, confirmedRate: confirmed.outputFps)
        return begin(at: index)
    }

    private mutating func begin(at index: Int) -> ImportJob {
        jobs[index].status = .running; jobs[index].stage = L10n.text("job.preparing")
        runningIndex = index
        return jobs[index]
    }
    public mutating func progress(id: UUID, stage: String, fraction: Double?, phase: String? = nil,
                                  now: Double = ProcessInfo.processInfo.systemUptime) {
        guard let index = activeIndex(for: id) else { return }
        runningIndex = index
        jobs[index].measure(stage: phase, fraction: fraction, now: now)
        let progress = fraction.map { min(1, max(0, $0)) }
        guard jobs[index].stage != stage || jobs[index].progress != progress else { return }
        jobs[index].stage = stage
        jobs[index].progress = progress
    }
    public mutating func finish(id: UUID, skipped: Bool = false, failure: BackendFailure? = nil, summary: String? = nil) {
        guard let index = activeIndex(for: id) else { return }
        runningIndex = nil
        jobs[index].summary = failure == nil ? summary : nil
        if let failure {
            jobs[index].status = .failed(failure.userMessage); jobs[index].stage = failure.userMessage
            jobs[index].failureDetail = failure.localizedDetail ?? failure.message
            if failure.pausesQueue { paused = true }
        } else {
            jobs[index].status = skipped ? .skipped : .imported
            jobs[index].stage = skipped ? L10n.text("job.skipped") : L10n.text("job.imported")
            jobs[index].progress = 1
        }
    }
    /// Reorder waiting items only. The current item and historical rows keep
    /// their positions, even when the queue interleaves retries and failures.
    @discardableResult public mutating func moveWaiting(id: UUID, before target: UUID?) -> Bool {
        let positions = jobs.indices.filter { jobs[$0].status == .waiting }
        var pending = positions.map { jobs[$0] }
        guard let from = pending.firstIndex(where: { $0.id == id }), target != id else { return false }
        let item = pending.remove(at: from)
        if let target {
            guard let to = pending.firstIndex(where: { $0.id == target }) else { return false }
            pending.insert(item, at: to)
        } else { pending.append(item) }
        for (i, job) in zip(positions, pending) { jobs[i] = job }
        return true
    }
    public mutating func cancel(id: UUID, running: Bool = false) {
        guard let index = jobs.firstIndex(where: { $0.id == id && $0.status == (running ? .running : .waiting) }) else { return }
        if running { runningIndex = nil }
        jobs[index].status = .cancelled; jobs[index].stage = L10n.text("job.stopped")
    }
    public mutating func clearPending() {
        for index in jobs.indices where jobs[index].status == .waiting {
            jobs[index].status = .cancelled; jobs[index].stage = L10n.text("job.stopped")
        }
    }
    public mutating func clearFinished() {
        jobs.removeAll { $0.status != .waiting && $0.status != .running }
        runningIndex = jobs.firstIndex { $0.status == .running }
    }

    private func activeIndex(for id: UUID) -> Int? {
        if let runningIndex, jobs.indices.contains(runningIndex),
           jobs[runningIndex].id == id, jobs[runningIndex].status == .running { return runningIndex }
        // The public value model permits callers to replace jobs. Validate a
        // cached position before using it, and recover after structural changes.
        return jobs.firstIndex { $0.id == id && $0.status == .running }
    }
}
