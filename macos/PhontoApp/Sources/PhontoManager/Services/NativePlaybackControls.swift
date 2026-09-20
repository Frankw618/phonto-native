import AVKit
import PhontoCore

/// Shared public AVKit transport configuration for editable and imported media.
@MainActor enum NativePlaybackControls {
    static func supportedSpeed(_ value: Double) -> Double? {
        guard value.isFinite else { return nil }
        return ClipEdit.speeds.first { abs($0 - value) < 0.000001 }
    }

    static func configure(_ view: AVPlayerView) {
        if view.controlsStyle != .inline { view.controlsStyle = .inline }
        if view.videoGravity != .resizeAspect { view.videoGravity = .resizeAspect }
        if view.allowsPictureInPicturePlayback { view.allowsPictureInPicturePlayback = false }
        if view.showsFullScreenToggleButton { view.showsFullScreenToggleButton = false }
        if view.showsSharingServiceButton { view.showsSharingServiceButton = false }
        if view.updatesNowPlayingInfoCenter { view.updatesNowPlayingInfoCenter = false }
        if view.speeds.map(\.rate) != ClipEdit.speeds.map(Float.init) {
            view.speeds = ClipEdit.speeds.map {
                AVPlaybackSpeed(rate: Float($0), localizedName: "\($0.formatted())×")
            }
        }
    }

    static func select(_ speed: Double, in view: AVPlayerView) {
        guard view.player != nil,
              let option = view.speeds.first(where: { abs(Double($0.rate) - speed) < 0.000001 }) else { return }
        // defaultRate alone need not immediately update AVKit's selected item.
        if view.selectedSpeed?.rate != option.rate { view.selectSpeed(option) }
    }
}
