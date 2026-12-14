import SwiftUI
import AVFoundation
import PhontoCore

/// Mask real AVPlayerLayers using a common scale and pan, including when the
/// processed raster and the source have different pixel dimensions.
struct ComparisonCanvas: NSViewRepresentable {
    let playback: ComparisonPlayback
    let divider: CGFloat
    let sideBySide: Bool
    let zoom: CGFloat
    let pan: CGSize

    func makeNSView(context: Context) -> Surface { Surface() }

    func updateNSView(_ view: Surface, context: Context) {
        if view.before.player !== playback.reference { view.before.player = playback.reference }
        if view.after.player !== playback.processed { view.after.player = playback.processed }
        view.divider = divider; view.sideBySide = sideBySide
        view.zoom = zoom; view.pan = pan; view.needsLayout = true
    }

    static func dismantleNSView(_ view: Surface, coordinator: ()) {
        view.before.player = nil; view.after.player = nil
    }

    final class Surface: NSView {
        let before = AVPlayerLayer(), after = AVPlayerLayer()
        private let left = CALayer(), right = CALayer()
        var divider: CGFloat = 0.5, zoom: CGFloat = 1
        var pan: CGSize = .zero
        var sideBySide = false

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
            for (window, video) in [(left, before), (right, after)] {
                window.masksToBounds = true
                video.videoGravity = .resizeAspect
                layer?.addSublayer(window); window.addSublayer(video)
            }
        }
        required init?(coder: NSCoder) { nil }

        override func layout() {
            super.layout()
            CATransaction.begin()
            defer { CATransaction.commit() }
            CATransaction.setDisableActions(true)
            let split = bounds.width * (sideBySide ? 0.5 : divider)
            left.frame = CGRect(x: 0, y: 0, width: split, height: bounds.height)
            right.frame = CGRect(x: split, y: 0, width: bounds.width - split, height: bounds.height)
            let w = sideBySide ? bounds.width / 2 : bounds.width
            let h = bounds.height
            let reference = CGRect(x: w * (1 - zoom) * (0.5 + pan.width),
                                   y: h * (1 - zoom) * (0.5 - pan.height),
                                   width: w * zoom, height: h * zoom)
            before.frame = reference
            after.frame = reference.offsetBy(dx: sideBySide ? 0 : -split, dy: 0)
        }
    }
}
