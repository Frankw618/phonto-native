import AppKit
import AVKit
import SwiftUI
import Testing
import PhontoCore
@testable import PhontoManager

private struct NoLoopLayoutIO: WallpaperBackend {
    func performRequest(_ arguments: [String], expectedCommand: String, progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        throw BackendFailure(code: "test_unexpected_io", message: "Loop editor fixture must not use the backend")
    }
}
@MainActor private final class LoopLayoutFrame { var root = CGRect.zero }
@MainActor private func loopPlayers(in view: NSView) -> [AVPlayerView] {
    (view as? AVPlayerView).map { [$0] } ?? view.subviews.flatMap { loopPlayers(in: $0) }
}

@Test(arguments: [false, true], [nil, 0.41, 0.93] as [Double?]) @MainActor func loopCandidatesFitEditorWithRealNativePlayerMounted(longDiagnostics: Bool, selectionSeam: Double?) async throws {
    LayoutTestSupport.prepareApplication()
    let movie = try #require(Bundle.module.url(forResource: "solid-4s", withExtension: "mp4"))
    for size in [CGSize(width: 1030, height: 810), CGSize(width: 960, height: 730)] {
        let store = AppStore(client: NoLoopLayoutIO())
        var draft = VideoDraft(url: movie, duration: 4, width: 32, height: 32)
        if longDiagnostics {
            draft.frameAnalysisMessage = String(repeating: L10n.text("backend.detail.missing_encoded_temporal_layers") + " ", count: 4)
            draft.processing.interpolateFps = 240
        }
        draft.loopAnalysis = try LoopAnalysis(BackendEvent.decode(JSONSerialization.data(withJSONObject: [
            "version": 1, "type": "result", "command": "loop_analysis", "input_path": movie.path,
            "duration_seconds": 4, "nominal_fps": 30, "frames": 120,
            "candidates": [
                ["start_seconds": 0.0, "end_seconds": 2.0, "score": 0.95, "frames": 60],
                ["start_seconds": 0.5, "end_seconds": 3.0, "score": 0.91, "frames": 75],
                ["start_seconds": 1.5, "end_seconds": 3.8, "score": 0.86, "frames": 69]
            ], "reason": NSNull(), "selection_seam": selectionSeam.map { $0 as Any } ?? NSNull()
        ])))
        draft.loopAnalysisSettings = draft.loopSearchSettings
        store.drafts = [draft]; store.editorPresented = true
        let measured = LoopLayoutFrame()
        let host = NSHostingView(rootView: EditorView(store: store)
            .background(Color(nsColor: .windowBackgroundColor))
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { measured.root = $0 })
        host.sizingOptions = []; host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.contentView = nil; window.close() }
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(30)) }
        window.setContentSize(size)
        host.layoutSubtreeIfNeeded()
        let player = try #require(loopPlayers(in: host).first)
        let scroll = try #require(player.enclosingScrollView)
        let document = try #require(scroll.documentView)
        // The loop estimates and candidate controls are below the preview.
        // Capture the actual editor tail instead of an off-screen model state.
        let bottom = document.isFlipped
            ? max(document.bounds.minY, document.bounds.maxY - scroll.contentView.bounds.height)
            : document.bounds.minY
        scroll.contentView.scroll(to: CGPoint(x: document.bounds.minX, y: bottom))
        scroll.reflectScrolledClipView(scroll.contentView)
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(30)) }
        #expect(measured.root.width > 0 && measured.root.height > 0)
        #expect(measured.root.width <= size.width + 1 && measured.root.height <= size.height + 1)
        #expect(loopPlayers(in: host).count == 1)
        #expect(document.bounds.width <= scroll.contentView.bounds.width + 1)
        if document.isFlipped {
            #expect(document.visibleRect.maxY >= document.bounds.maxY - 1)
        } else {
            #expect(document.visibleRect.minY <= document.bounds.minY + 1)
        }
        #expect(store.drafts[0].loopAnalysis?.candidates.count == 3)
        #expect(store.drafts[0].loopAnalysisIsCurrent)
        #expect(store.drafts[0].currentLoopSeam == selectionSeam)
        let scenario = longDiagnostics ? "editor-long-diagnostic" : "editor"
        let seamScenario = selectionSeam.map { "seam-\(Int(($0 * 100).rounded()))" } ?? "no-seam"
        try LayoutTestSupport.snapshot(host, name: "\(scenario)-\(seamScenario)-\(Int(size.width))x\(Int(size.height))")
    }
}
