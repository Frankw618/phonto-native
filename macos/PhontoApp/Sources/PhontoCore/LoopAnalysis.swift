import Foundation

public struct LoopSearchSettings: Equatable, Sendable {
    public let edit: ClipEdit
    public let tidyFrames: Bool
    public let interpolateFps: Int?
    public init(edit: ClipEdit, tidyFrames: Bool, interpolateFps: Int?) {
        self.edit = edit; self.tidyFrames = tidyFrames; self.interpolateFps = interpolateFps
    }
}

/// Source-track-relative, half-open selection [startSeconds, endSeconds).
public struct LoopCandidate: Codable, Equatable, Identifiable, Sendable {
    public let startSeconds: Double
    public let endSeconds: Double
    public let score: Double
    public let frames: Int
    public var id: String { "\(startSeconds):\(endSeconds)" }
    public var duration: Double { endSeconds - startSeconds }
    enum CodingKeys: String, CodingKey {
        case startSeconds = "start_seconds", endSeconds = "end_seconds", score, frames
    }
    public init(startSeconds: Double, endSeconds: Double, score: Double, frames: Int) {
        self.startSeconds = startSeconds; self.endSeconds = endSeconds; self.score = score; self.frames = frames
    }
    public func isValid(duration: Double) -> Bool {
        startSeconds.isFinite && endSeconds.isFinite && score.isFinite &&
        startSeconds >= 0 && endSeconds > startSeconds && endSeconds <= duration + 0.000001 &&
        (0...1).contains(score) && frames > 1
    }
    /// Loops up to three minutes are searched; longer selections are capped.
    public static let longestSearchSeconds: Double = 180
    /// Whether the draft's current selection is this candidate (within a microsecond).
    public func matches(_ edit: ClipEdit) -> Bool {
        abs(edit.start - startSeconds) <= 0.000001 && abs(edit.end - endSeconds) <= 0.000001
    }
}

public struct LoopAnalysis: Sendable, Equatable {
    public let candidates: [LoopCandidate]
    public let reason: String?
    public let duration: Double
    public let frames: Int
    /// How well the analysed selection loops onto itself (0–1); nil when static or too short.
    public let selectionSeam: Double?
    public init(_ event: BackendEvent) throws {
        try event.validated(for: .loopAnalysis)
        guard let candidates = event.candidates, let duration = event.durationSeconds, let frames = event.frames else {
            throw BackendFailure(code: "protocol_error", message: "Incomplete loop analysis result.")
        }
        self.candidates = candidates; reason = event.reason; self.duration = duration; self.frames = frames
        selectionSeam = event.selectionSeam.flatMap { $0.isFinite && (0...1).contains($0) ? $0 : nil }
    }
    /// The candidates' own acceptance line; a seam at or above it is usable as-is.
    public static let usableSeam = 0.75
    public var selectionSeamSummary: String? {
        guard let selectionSeam else { return nil }
        return Self.seamSummary(selectionSeam)
    }
    public static func seamSummary(_ score: Double) -> String {
        let percent = Int((score * 100).rounded())
        return score >= Self.usableSeam
            ? L10n.format("loop.seam_good", percent)
            : L10n.format("loop.seam_poor", percent)
    }
    public var emptyReason: String? {
        switch reason {
        case "static": L10n.text("loop.static")
        case "no_match": L10n.text("loop.no_match")
        default: nil
        }
    }
}
