import Foundation

public struct PreviewSize: Equatable, Sendable {
    public let width: Double
    public let height: Double
}

public enum PreviewLayout {
    /// Only the preview leaf receives a bounded size. No infinite-height layout
    /// preference propagates from a video view into the surrounding window.
    public static func fit(videoWidth: Double, videoHeight: Double, availableWidth: Double,
                           maximumHeight: Double, nativeControls: Bool = false,
                           minimumControlsWidth: Double = 400) -> PreviewSize {
        let widthLimit = availableWidth.isFinite && availableWidth > 0 ? availableWidth : 640
        let heightLimit = maximumHeight.isFinite && maximumHeight > 0 ? maximumHeight : 360
        let ratio = videoWidth.isFinite && videoHeight.isFinite && videoWidth > 0 && videoHeight > 0
            ? videoWidth / videoHeight : 16.0 / 9.0
        let width = min(widthLimit, heightLimit * ratio)
        let height = width / ratio
        if nativeControls {
            // A landscape frame can already fit AVKit's filmstrip. Stretching
            // just its width to the whole row creates avoidable side bars.
            // Reserve extra room only for narrow or very short video frames.
            let trimWidth = width >= min(560, widthLimit) ? width : widthLimit
            return PreviewSize(width: trimWidth, height: min(heightLimit, max(260, height)))
        }
        // Normal native playback controls need a usable width on portrait clips.
        // Only widen when necessary; landscape/wide clips keep their fitted frame.
        let controlsFloor = minimumControlsWidth.isFinite ? min(widthLimit, max(0, minimumControlsWidth)) : 0
        return PreviewSize(width: max(width, controlsFloor), height: height)
    }
}
