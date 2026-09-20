import AppKit
import AVKit
import Testing
import PhontoCore
@testable import PhontoManager

@Test @MainActor func freshPreviewDoesNotRequestNativeTrimWithoutButtonAction() async {
    LayoutTestSupport.prepareApplication()
    let controller = PreviewController()
    controller.player = AVPlayer()
    let draft = VideoDraft(url: URL(fileURLWithPath: "/tmp/not-read-for-manual-trim-test.mov"), duration: 6, width: 1920, height: 1080)
    var readinessEvents = 0, activityEvents = 0, completions = 0
    let bridge = NativeTrimPlayerView(controller: controller, draft: draft, requestID: 0,
                                     mayBegin: { true }, activityChanged: { _ in activityEvents += 1 },
                                     readinessChanged: { _ in readinessEvents += 1 }, reviewed: { _, _ in completions += 1 })
    let coordinator = NativeTrimPlayerView.Coordinator(parent: bridge)
    let view = AVPlayerView()
    view.player = controller.player
    coordinator.update(parent: bridge, view: view)
    await Task.yield()
    await Task.yield()
    #expect(readinessEvents == 0 && activityEvents == 0 && completions == 0)
    #expect(view.controlsStyle == .inline)
    #expect(view.speeds.map(\.rate) == ClipEdit.speeds.map(Float.init))
    #expect(!view.updatesNowPlayingInfoCenter)
    #expect(!controller.isNativeTrimming)
    coordinator.invalidate()
    controller.stop()
    view.player = nil
}
