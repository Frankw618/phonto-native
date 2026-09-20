import PhontoCore
import AVFoundation

/// A shorter video timeline may be required by either an overstated video
/// track or a legitimate audio tail. Both retain overlapping preview audio.
@MainActor enum PreviewTimeline {
    enum Failure: LocalizedError {
        case invalidRange, missingVideo, cannotCreateTrack
        var errorDescription: String? {
            switch self {
            case .invalidRange: L10n.text("ui.preview.invalid_range")
            case .missingVideo: L10n.text("ui.preview.missing_video")
            case .cannotCreateTrack: L10n.text("ui.preview.cannot_create_track")
            }
        }
    }

    static func prepare(asset: AVAsset, trackStart: Double, duration: Double, tolerance: Double) async throws -> AVMutableComposition? {
        guard trackStart.isFinite, duration.isFinite, duration > 0 else { throw Failure.invalidRange }
        let declared = try await asset.load(.duration)
        guard declared.isNumeric else { throw Failure.invalidRange }
        guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.missingVideo }
        let videoRange = try await video.load(.timeRange)
        guard videoRange.isValid, videoRange.duration.isNumeric else { throw Failure.invalidRange }
        let overstatedVideo = videoRange.duration.seconds > duration + tolerance
        let audioOrContainerTail = declared.seconds > trackStart + duration + tolerance
        guard overstatedVideo || audioOrContainerTail else { return nil }
        let range = CMTimeRange(start: CMTime(seconds: trackStart, preferredTimescale: 1_000_000),
                                duration: CMTime(seconds: duration, preferredTimescale: 1_000_000))
        let composition = AVMutableComposition()
        guard let target = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw Failure.cannotCreateTrack
        }
        try target.insertTimeRange(range, of: video, at: .zero)
        target.preferredTransform = try await video.load(.preferredTransform)
        for audio in try await asset.loadTracks(withMediaType: .audio) {
            let intersection = CMTimeRangeGetIntersection(try await audio.load(.timeRange), otherRange: range)
            guard intersection.isValid, intersection.duration.isNumeric, intersection.duration.seconds > 0 else { continue }
            guard let audioTarget = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw Failure.cannotCreateTrack
            }
            try audioTarget.insertTimeRange(intersection, of: audio, at: intersection.start - range.start)
        }
        return composition
    }
}
