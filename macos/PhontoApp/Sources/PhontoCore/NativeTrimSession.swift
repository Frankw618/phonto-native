import Foundation

public enum NativeTrimDecision: Sendable {
    case confirm(absoluteStart: Double?, absoluteEnd: Double?)
    case cancel
}

public enum NativeTrimCompletion: Equatable, Sendable {
    case ignored
    case accepted(ClipEdit)
    case invalid(previous: ClipEdit)
}

/// A temporary UI edit, with no file or catalog writes. The token belongs to one
/// draft/player lifetime, so delayed AVKit callbacks cannot alter another draft.
public struct NativeTrimSession: Sendable {
    private struct Pending: Sendable {
        let token: UUID
        let draftID: UUID
        let original: ClipEdit
        let duration: Double
        let trackStart: Double
    }
    private var pending: Pending?
    public init() {}
    public var isActive: Bool { pending != nil }

    public mutating func begin(draftID: UUID, edit: ClipEdit, duration: Double, trackStart: Double) -> UUID? {
        guard pending == nil, edit.isValid(duration: duration), trackStart.isFinite else { return nil }
        let token = UUID()
        pending = Pending(token: token, draftID: draftID, original: edit, duration: duration, trackStart: trackStart)
        return token
    }

    public mutating func finish(token: UUID, draftID: UUID, decision: NativeTrimDecision) -> NativeTrimCompletion {
        guard let current = pending, current.token == token, current.draftID == draftID else { return .ignored }
        pending = nil
        switch decision {
        case .cancel:
            return .accepted(current.original)
        case .confirm(let absoluteStart, let absoluteEnd):
            // Invalid CMTime boundaries mean no playback bound. Treat them as the
            // video track's natural endpoints, never as the asset's audio tail.
            let start = (absoluteStart ?? current.trackStart) - current.trackStart
            let end = (absoluteEnd ?? (current.trackStart + current.duration)) - current.trackStart
            guard start.isFinite, end.isFinite else { return .invalid(previous: current.original) }

            // AVPlayerItem boundaries are seeded at microsecond resolution. Keep
            // exact probe values on no-op, avoiding a new UUID from harmless
            // CMTime conversion (e.g. 10.927583333333333 -> 10.927583).
            let epsilon = 0.000001
            func preserve(_ value: Double, previous: Double, natural: Double) -> Double {
                if abs(value - previous) <= epsilon { return previous }
                if abs(value - natural) <= epsilon { return natural }
                return value
            }
            let edit = ClipEdit(start: preserve(start, previous: current.original.start, natural: 0),
                                end: preserve(end, previous: current.original.end, natural: current.duration),
                                speed: current.original.speed)
            guard edit.start >= 0, edit.end <= current.duration, edit.isValid(duration: current.duration) else {
                return .invalid(previous: current.original)
            }
            return .accepted(edit)
        }
    }

    public mutating func invalidate() { pending = nil }
}
