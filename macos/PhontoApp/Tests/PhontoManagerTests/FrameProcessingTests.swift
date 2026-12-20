import AppKit
import SwiftUI
import Testing
import PhontoCore
@testable import PhontoManager

private struct NoFrameProcessingIO: WallpaperBackend {
    func performRequest(_ arguments: [String], expectedCommand: String,
             progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        throw BackendFailure(code: "test_unexpected_io", message: "Editing processing controls must not use the backend")
    }
}

@MainActor @Observable private final class FrameProcessingState {
    var interpolateFps: Int?
    var enabled = true
}

@MainActor private struct FrameProcessingFixture: View {
    @Bindable var state: FrameProcessingState

    var body: some View {
        FrameProcessingSection(interpolateFps: $state.interpolateFps,
                               analysis: nil, message: nil, analyzing: false, fraction: nil,
                               canAnalyze: true, analyze: {}, cancel: {})
            .disabled(!state.enabled)
            .padding(20)
    }
}

@MainActor private func interpolationControl(in view: NSView) throws -> NSSegmentedControl {
    func controls(_ view: NSView) -> [NSSegmentedControl] {
        (view as? NSSegmentedControl).map { [$0] } ?? view.subviews.flatMap(controls)
    }
    return try #require(controls(view).first { control in
        control.segmentCount == 4 && control.label(forSegment: 1) == "60 fps"
    })
}

@MainActor private func selectInterpolation(_ rate: Int?, in control: NSSegmentedControl) throws {
    let label = rate.map { "\($0) fps" } ?? L10n.text("ui.editor.interpolation_off")
    let index = try #require((0..<control.segmentCount).first { control.label(forSegment: $0) == label })
    #expect(control.isEnabled)
    control.selectedSegment = index
    let action = try #require(control.action)
    #expect(control.sendAction(action, to: control.target))
}

@MainActor private func settleFrameProcessing(_ host: NSView) async throws {
    for _ in 0..<3 {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(20))
    }
}

@Test @MainActor func frameProcessingInterpolationControlUpdatesAndRespectsBusyState() async throws {
    LayoutTestSupport.prepareApplication()
    let state = FrameProcessingState()
    let (host, window) = LayoutTestSupport.mount(FrameProcessingFixture(state: state), size: CGSize(width: 760, height: 250))
    defer { LayoutTestSupport.unmount(window) }
    try await settleFrameProcessing(host)
    let control = try interpolationControl(in: host)

    // Exercise the real AppKit control's target/action, not the binding setter.
    for rate: Int? in [60, 120, 240, nil] {
        try selectInterpolation(rate, in: control)
        try await settleFrameProcessing(host)
        #expect(state.interpolateFps == rate)
    }
    state.enabled = false
    try await settleFrameProcessing(host)
    #expect(!control.isEnabled)
    #expect(state.interpolateFps == nil)
}

@Test @MainActor func editorProcessingBindingsInvalidateThePreviousLoopSettings() async throws {
    LayoutTestSupport.prepareApplication()
    let movie = try #require(Bundle.module.url(forResource: "solid-4s", withExtension: "mp4"))
    var draft = VideoDraft(url: movie, duration: 4, width: 32, height: 32)
    draft.edit = ClipEdit(start: 1, end: 3, speed: 0.5)
    draft.loopAnalysisSettings = draft.loopSearchSettings
    draft.loopAnalysisMessage = "Previous loop search"
    let store = AppStore(client: NoFrameProcessingIO())
    store.drafts = [draft]
    store.editorPresented = true
    let (host, window) = LayoutTestSupport.mount(EditorView(store: store), size: CGSize(width: 1030, height: 810))
    defer { LayoutTestSupport.unmount(window) }
    try await settleFrameProcessing(host)
    try selectInterpolation(60, in: interpolationControl(in: host))
    try await settleFrameProcessing(host)
    #expect(store.drafts[0].id == draft.id && store.drafts[0].processing.interpolateFps == 60)
    #expect(store.drafts[0].loopAnalysisSettings == nil && store.drafts[0].loopAnalysisMessage == nil)
    try selectInterpolation(nil, in: interpolationControl(in: host))
    try await settleFrameProcessing(host)
    let ordinary = store.drafts[0]
    #expect(ordinary.processing.interpolateFps == nil)
    #expect(ordinary.url == movie && ordinary.edit == draft.edit && ordinary.id == draft.id)
    let arguments = BackendArguments.install(ordinary)
    #expect(!arguments.contains("--tidy-frames") && !arguments.contains("--interpolate-fps"))
}

@Test @MainActor func superResolutionAndQualityFitNativeEditorAndPreserveClip() async throws {
    LayoutTestSupport.prepareApplication()
    let movie = try #require(Bundle.module.url(forResource: "solid-4s", withExtension: "mp4"))
    var draft = VideoDraft(url: movie, duration: 4, width: 1280, height: 720, nominalFps: 24,
                           resolutionSupport: .init(available: [.oneAndHalf, .double, .triple, .quad, .fastOneAndHalf], model: .ready))
    draft.edit = ClipEdit(start: 0.5, end: 3, speed: 0.5)
    draft.processing = .init(interpolateFps: 120, superResolution: .triple, quality: .high)
    let store = catalogReadyFixture(AppStore(client: NoFrameProcessingIO()))
    store.drafts = [draft]; store.editorPresented = true
    let (host, window) = LayoutTestSupport.mount(EditorView(store: store)
        .background(Color(nsColor: .windowBackgroundColor)), size: CGSize(width: 960, height: 730))
    defer { LayoutTestSupport.unmount(window) }
    try await settleFrameProcessing(host)
    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    let controls = descendants(host).compactMap { $0 as? NSSegmentedControl }
    let quality = try #require(controls.first { $0.segmentCount == 3 && $0.label(forSegment: 1) == EncodingQuality.high.title })
    quality.selectedSegment = 2
    let action = try #require(quality.action)
    #expect(quality.sendAction(action, to: quality.target))
    try await settleFrameProcessing(host)
    #expect(store.drafts[0].processing.quality == .ultra)
    let interpolation = try interpolationControl(in: host)
    let scroll = try #require(interpolation.enclosingScrollView)
    let document = try #require(scroll.documentView)
    scroll.contentView.scroll(to: CGPoint(x: 0, y: document.isFlipped ? max(0, document.bounds.maxY - scroll.contentView.bounds.height) : 0))
    scroll.reflectScrolledClipView(scroll.contentView)
    try await settleFrameProcessing(host)
    #expect(document.bounds.width <= scroll.contentView.bounds.width + 1)
    #expect(store.drafts[0].edit == draft.edit)
    #expect(store.drafts[0].processing.superResolution == .triple && store.drafts[0].processing.interpolateFps == 120)
    try LayoutTestSupport.snapshot(host, name: "enhanced-video")
    try selectInterpolation(240, in: interpolation)
    try await settleFrameProcessing(host)
    let extreme = try #require(descendants(host).compactMap { $0 as? NSSegmentedControl }
        .first { $0.segmentCount == 4 && $0.label(forSegment: 3) == EncodingQuality.extreme.title })
    extreme.selectedSegment = 3
    let chooseExtreme = try #require(extreme.action)
    #expect(extreme.sendAction(chooseExtreme, to: extreme.target))
    try await settleFrameProcessing(host)
    #expect(store.drafts[0].processing.quality == .extreme)
    #expect(store.drafts[0].outputSummary?.contains("3840 × 2160 · 240 fps · 160 Mbps") == true)
    #expect(document.bounds.width <= scroll.contentView.bounds.width + 1)
    try LayoutTestSupport.snapshot(host, name: "extreme-video")
    try selectInterpolation(nil, in: interpolation)
    try await settleFrameProcessing(host)
    #expect(store.drafts[0].processing == VideoProcessingOptions(superResolution: .triple, quality: .ultra))
}
