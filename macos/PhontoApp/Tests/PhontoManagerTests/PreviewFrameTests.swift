import AppKit
import AVKit
import Observation
import SwiftUI
import Testing
@testable import PhontoManager

@MainActor @Observable
private final class PreviewFixtureState {
    var videoSize = CGSize(width: 1920, height: 1080)
}

@MainActor
private struct PreviewFrameFixture: View {
    let state: PreviewFixtureState
    let padding: CGFloat
    let maximumHeight: CGFloat
    var body: some View {
        RatioPreviewFrame(videoSize: state.videoSize, maximumHeight: maximumHeight) {
            NativeVideoPreview(player: nil)
        }.padding(padding)
    }
}

@MainActor
private func playerView(in root: NSView) -> AVPlayerView? {
    if let player = root as? AVPlayerView { return player }
    for child in root.subviews {
        if let found = playerView(in: child) { return found }
    }
    return nil
}

@Test @MainActor func firstPreviewLayoutFitsActualLibraryAndEditorParentWidths() async {
    LayoutTestSupport.prepareApplication()
    for (width, padding, cap) in [(560.0, 24.0, 460.0), (720.0, 20.0, 360.0)] {
        let state = PreviewFixtureState()
        let host = NSHostingView(rootView: PreviewFrameFixture(state: state, padding: padding, maximumHeight: cap))
        host.sizingOptions = []
        host.frame = CGRect(x: 0, y: 0, width: width, height: 600)
        // An unshown window gives NSHostingView the production AppKit layout
        // environment without opening, quitting, or reading any user's window.
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        guard let player = playerView(in: host) else {
            Issue.record("Native AVPlayerView was not created for layout test")
            window.close()
            continue
        }
        // Check the first layout, before width state can hide a first-open bug.
        var rect = host.convert(player.bounds, from: player)
        #expect(rect.minX >= padding - 1)
        #expect(rect.maxX <= width - padding + 1)
        #expect(rect.width <= width - 2 * padding + 1)
        #expect(abs(rect.width / rect.height - 16.0 / 9.0) < 0.01)
        #expect(rect.height <= cap + 1)

        // This is the same observable size update presentationSize delivers when
        // a rotated or portrait managed MOV becomes ready for display.
        state.videoSize = CGSize(width: 1080, height: 1920)
        await Task.yield()
        host.layoutSubtreeIfNeeded()
        await Task.yield()
        host.layoutSubtreeIfNeeded()
        rect = host.convert(player.bounds, from: player)
        #expect(rect.minX >= padding - 1 && rect.maxX <= width - padding + 1)
        #expect(rect.width >= min(400, width - 2 * padding) - 1)
        #expect(player.videoGravity == .resizeAspect)
        #expect(rect.height * 9.0 / 16.0 <= rect.width + 1)
        #expect(rect.height <= cap + 1)
        window.contentView = nil
        window.close()
    }
}
