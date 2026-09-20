import AppKit
import SwiftUI
import Testing
import PhontoCore
@testable import PhontoManager

private struct NoFrameProcessingIO: WallpaperBackend {
    func run(_ arguments: [String], expectedCommand: String,
             progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        throw BackendFailure(code: "test_unexpected_io", message: "Editing processing controls must not use the backend")
    }
}

@MainActor @Observable private final class FrameProcessingState {
    var tidyFrames = false
    var interpolateFps: Int?
    var enabled = true
}

@MainActor private struct FrameProcessingFixture: View {
    @Bindable var state: FrameProcessingState

    var body: some View {
        FrameProcessingSection(tidyFrames: $state.tidyFrames, interpolateFps: $state.interpolateFps,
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
        control.segmentCount == 3 && control.label(forSegment: 1) == "120 fps"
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

@Test @MainActor func frameProcessingInterpolationPreservesTheIndependentTidyChoice() async throws {
    LayoutTestSupport.prepareApplication()
    let state = FrameProcessingState()
    let (host, window) = LayoutTestSupport.mount(FrameProcessingFixture(state: state), size: CGSize(width: 760, height: 250))
    defer { LayoutTestSupport.unmount(window) }
    try await settleFrameProcessing(host)
    let control = try interpolationControl(in: host)

    // Exercise the real AppKit control's target/action, not the binding setter.
    for tidy in [false, true] {
        state.tidyFrames = tidy
        try await settleFrameProcessing(host)
        for rate: Int? in [120, 240, nil] {
            try selectInterpolation(rate, in: control)
            try await settleFrameProcessing(host)
            #expect(state.interpolateFps == rate && state.tidyFrames == tidy)
        }
    }
    state.enabled = false
    try await settleFrameProcessing(host)
    #expect(!control.isEnabled)
    #expect(state.interpolateFps == nil && state.tidyFrames)
}

@Test @MainActor func editorProcessingBindingsInvalidateThePreviousLoopSettings() async throws {
    LayoutTestSupport.prepareApplication()
    let movie = try #require(Bundle.module.url(forResource: "solid-4s", withExtension: "mp4"))
    var draft = VideoDraft(url: movie, duration: 4, width: 32, height: 32)
    draft.loopAnalysisSettings = draft.loopSearchSettings
    draft.loopAnalysisMessage = "Previous loop search"
    let store = AppStore(client: NoFrameProcessingIO())
    store.drafts = [draft]
    store.editorPresented = true
    let (host, window) = LayoutTestSupport.mount(EditorView(store: store), size: CGSize(width: 1030, height: 810))
    defer { LayoutTestSupport.unmount(window) }
    try await settleFrameProcessing(host)
    try selectInterpolation(120, in: interpolationControl(in: host))
    try await settleFrameProcessing(host)
    #expect(store.drafts[0].id == draft.id && store.drafts[0].interpolateFps == 120)
    #expect(!store.drafts[0].tidyFrames)
    #expect(store.drafts[0].loopAnalysisSettings == nil && store.drafts[0].loopAnalysisMessage == nil)
}
