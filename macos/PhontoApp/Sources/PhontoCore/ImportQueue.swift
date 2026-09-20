import Foundation

public enum JobStatus: Equatable, Sendable {
    case waiting, running, imported, skipped, failed(String), cancelled
    public var isWaiting: Bool { self == .waiting }
}

public struct ImportJob: Identifiable, Sendable {
    public let id = UUID()
    public let draft: VideoDraft
    public let variantID: String
    public var status: JobStatus = .waiting
    public var stage = L10n.text("job.waiting")
    public var progress: Double?
    /// The helper's own reason for a failure; the technical message when it has none.
    public var failureDetail: String?
    /// What the helper reports about a finished import, such as tidied frames.
    public var summary: String?
    public init(draft: VideoDraft, variantID: String) {
        self.draft = draft; self.variantID = variantID
    }
}

public struct ImportQueue: Sendable {
    public var jobs: [ImportJob] = []
    public var paused = false
    public init() {}
    public var hasRunning: Bool { jobs.contains { $0.status == .running } }
    public var pendingCount: Int { jobs.filter { $0.status == .waiting }.count }
    public mutating func append(_ job: ImportJob) {
        var value = job
        if jobs.contains(where: { $0.variantID == job.variantID && [.waiting, .running].contains($0.status) }) {
            value.status = .skipped; value.stage = L10n.text("job.duplicate_queued")
        }
        jobs.append(value)
    }
    public mutating func beginNext() -> ImportJob? {
        guard !paused, !hasRunning, let index = jobs.firstIndex(where: { $0.status == .waiting }) else { return nil }
        jobs[index].status = .running; jobs[index].stage = L10n.text("job.preparing")
        return jobs[index]
    }
    public mutating func progress(id: UUID, stage: String, fraction: Double?) {
        guard let index = jobs.firstIndex(where: { $0.id == id && $0.status == .running }) else { return }
        jobs[index].stage = stage
        jobs[index].progress = fraction.map { min(1, max(0, $0)) }
    }
    public mutating func finish(id: UUID, skipped: Bool = false, failure: BackendFailure? = nil, summary: String? = nil) {
        guard let index = jobs.firstIndex(where: { $0.id == id && $0.status == .running }) else { return }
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
    public mutating func clearPending() {
        for index in jobs.indices where jobs[index].status == .waiting {
            jobs[index].status = .cancelled; jobs[index].stage = L10n.text("job.stopped")
        }
    }
    public mutating func clearFinished() { jobs.removeAll { $0.status != .waiting && $0.status != .running } }
}
