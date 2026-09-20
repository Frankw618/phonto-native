import Foundation
import Testing
@testable import PhontoCore

private func loopEvent(candidates: [[String: Any]] = [], reason: Any = "no_match", frames: Int = 600) throws -> BackendEvent {
    try BackendEvent.decode(JSONSerialization.data(withJSONObject: [
        "version": 1, "type": "result", "command": "loop_analysis", "input_path": "/tmp/fixture.mov",
        "duration_seconds": 10, "nominal_fps": 60, "frames": frames, "candidates": candidates, "reason": reason
    ]))
}

@Test func loopProtocolValidatesHalfOpenBoundsScoresAndEmptyReasons() throws {
    let candidate: [String: Any] = ["start_seconds": 2, "end_seconds": 6, "score": 0.86, "frames": 240]
    let valid = try LoopAnalysis(loopEvent(candidates: [candidate], reason: NSNull()))
    #expect(valid.candidates.first?.duration == 4 && valid.reason == nil)
    #expect(try LoopAnalysis(loopEvent(reason: "static")).emptyReason?.contains(expectedText("still", "静止")) == true)
    #expect(try LoopAnalysis(loopEvent(frames: 0)).candidates.isEmpty)
    let malformed: [(String, Any)] = [("start_seconds", -1), ("end_seconds", 11), ("end_seconds", 2), ("score", 1.1), ("frames", 1)]
    for (key, value) in malformed {
        var wrong = candidate; wrong[key] = value
        #expect(throws: BackendFailure.self) { try LoopAnalysis(loopEvent(candidates: [wrong], reason: NSNull())) }
    }
    #expect(throws: BackendFailure.self) { try LoopAnalysis(loopEvent(candidates: [candidate], reason: "static")) }
    #expect(throws: BackendFailure.self) { try LoopAnalysis(loopEvent(reason: NSNull())) }
    #expect(throws: BackendFailure.self) { try LoopAnalysis(loopEvent(candidates: [candidate, candidate], reason: NSNull())) }
}

@Test(arguments: AppLanguage.allCases) func loopEstimateTemplatesPreserveNumericFormatting(language: AppLanguage) {
    let candidate = L10n.format("ui.loop.match", 2.346, 85.6, language: language)
    #expect(candidate.contains("2.35"))
    #expect(candidate.contains("86%"))
    for key in ["loop.seam_good", "loop.seam_poor"] {
        for percent in [0, 41, 93, 100] {
            let summary = L10n.format(key, percent, language: language)
            #expect(summary.contains("\(percent)%"))
        }
    }
}

private struct OutOfWindowLoopBackend: WallpaperBackend {
    func run(_ arguments: [String], expectedCommand: String, progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        try loopEvent(candidates: [["start_seconds": 1, "end_seconds": 6, "score": 0.9, "frames": 300]], reason: NSNull())
    }
}

@Test func loopPreparationRejectsSourceValidCandidateOutsideRequestedWindow() async throws {
    let service = VideoPreparationService(backend: OutOfWindowLoopBackend())
    await #expect(throws: BackendFailure.self) {
        try await service.analyzeLoop(URL(fileURLWithPath: "/tmp/fixture.mov"), edit: ClipEdit(start: 2, end: 8), tidyFrames: false, interpolateFps: nil)
    }
}
