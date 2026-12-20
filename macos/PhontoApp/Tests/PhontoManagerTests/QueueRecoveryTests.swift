import Foundation
import PhontoCore
import Testing
@testable import PhontoManager

private func pendingFixture(_ name: String) -> ImportJob {
    var draft = VideoDraft(url: URL(fileURLWithPath: "/synthetic/\(name).mov"), duration: 30, width: 1280, height: 720,
                           nominalFps: 24, averageFps: 23.4, sourceToken: UUID().uuidString)
    draft.edit = ClipEdit(start: 1, end: 12, speed: 1.25)
    draft.processing = VideoProcessingOptions(interpolateFps: 120, superResolution: .triple, quality: .high)
    return ImportJob(draft: draft, variantID: UUID().uuidString, confirmedRate: 120)
}

@Test func queueRecoveryRetains60AndExtremeWithoutRequiringModelDiscovery() throws {
    let suite = "local.queue.synthetic.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var queue = ImportQueue()
    for rate in [60, 240] {
        var draft = pendingFixture("rate-\(rate)").draft
        draft.processing = .init(interpolateFps: rate, superResolution: .triple, quality: rate == 240 ? .extreme : .standard)
        queue.append(ImportJob(draft: draft, variantID: UUID().uuidString, confirmedRate: Double(rate)))
    }
    try QueueCheckpoint.save(queue, in: defaults)
    let saved = try QueueCheckpoint.load(from: defaults)
    #expect(saved.map(\.draft.processing) == queue.jobs.map(\.draft.processing))
    #expect(saved.map(\.estimate) == queue.jobs.map(\.estimate))
    #expect(saved.allSatisfy { $0.estimate != nil })
}

@Test @MainActor func queueRecoveryLoadsPausedWithoutOpeningSourcesOrReplayingCompletedWork() throws {
    let suite = "local.queue.synthetic.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let a = pendingFixture("test-a"), b = pendingFixture("test-b"), c = pendingFixture("test-c")
    var queue = ImportQueue()
    [a, b, c].forEach { queue.append($0) }
    _ = queue.beginNext(); queue.finish(id: a.id)
    _ = queue.beginNext()
    try QueueCheckpoint.save(queue, in: defaults)
    let original = defaults.data(forKey: QueueCheckpoint.key)
    let store = AppStore(preferences: defaults)
    #expect(store.page == .queue && store.queue.paused && !store.queue.hasRunning)
    #expect(store.queue.pendingCount == 2 && store.recoveredJobs.count == 2)
    #expect(store.queue.jobs[0].draft.edit == b.draft.edit)
    #expect(store.queue.jobs[0].estimate != nil && store.queue.jobs[0].estimate == b.estimate)
    #expect(store.queue.jobs[0].draft.processing == b.draft.processing)
    #expect(store.queue.jobs[0].draft.sourceToken == b.draft.sourceToken)
    #expect(store.runQueue() == nil)
    #expect(defaults.data(forKey: QueueCheckpoint.key) == original)
    store.moveWaiting(IndexSet(integer: 0), to: 2)
    #expect(try QueueCheckpoint.load(from: defaults).map(\.variantID) == [c.variantID, b.variantID])
    store.cancelImport(store.queue.jobs[0].id)
    #expect(try QueueCheckpoint.load(from: defaults).map(\.variantID) == [b.variantID])
    store.stopPending()
    #expect(defaults.data(forKey: QueueCheckpoint.key) == nil)
    defaults.set(Data("malformed".utf8), forKey: QueueCheckpoint.key)
    let invalid = AppStore(preferences: defaults)
    #expect(invalid.queue.jobs.isEmpty && invalid.failure != nil)
}

@Test func queueRecoveryProgressIsMonotonicWithinAStageAndNeverUsesVerificationForETA() throws {
    var queue = ImportQueue()
    let a = pendingFixture("a"), b = pendingFixture("b"), c = pendingFixture("c")
    [a, b, c].forEach { queue.append($0) }
    _ = queue.beginNext()
    let rejected = queue.moveWaiting(id: a.id, before: c.id)
    let moved = queue.moveWaiting(id: c.id, before: b.id)
    #expect(!rejected && moved)
    #expect(queue.jobs.map(\.id) == [a.id, c.id, b.id])
    queue.progress(id: a.id, stage: "encoding", fraction: 0.1, phase: "transcoding", now: 100)
    queue.progress(id: a.id, stage: "encoding", fraction: 0.2, phase: "transcoding", now: 104)
    #expect(queue.jobs[0].estimatedSecondsLeft == nil)
    queue.progress(id: a.id, stage: "encoding", fraction: 0.31, phase: "transcoding", now: 105)
    queue.progress(id: a.id, stage: "encoding", fraction: 0.41, phase: "transcoding", now: 109)
    #expect(queue.jobs[0].estimatedSecondsLeft == 22)
    queue.progress(id: a.id, stage: "commit", fraction: nil, phase: "committing", now: 110)
    #expect(queue.jobs[0].committing && queue.jobs[0].estimatedSecondsLeft == nil)
    queue.paused = true
    queue.finish(id: a.id)
    let paused = queue.beginNext()
    #expect(paused == nil)
    queue.paused = false
    let next = queue.beginNext()
    #expect(next?.id == c.id)
}
