import AppKit
import AVFoundation
import SwiftUI
import Testing
@testable import PhontoCore
@testable import PhontoManager

private func sourceForComparison() -> URL {
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { root.deleteLastPathComponent() }
    return root.appendingPathComponent("tests/fixtures/media/motion-4s.mp4")
}

private func comparisonDraft() -> VideoDraft {
    VideoDraft(url: sourceForComparison(), duration: 4, width: 640, height: 360, nominalFps: 24,
               sourceToken: ProcessInfo.processInfo.environment["PHONTO_SYNTHETIC_TOKEN"] ?? UUID().uuidString,
               resolutionSupport: SuperResolutionSupport(available: [.oneAndHalf, .double, .fastDouble], model: .ready))
}

private func stagedSample(_ request: ComparisonRequest, root: URL) throws -> ComparisonSample {
    let ticket = UUID()
    let folder = root.appendingPathComponent("phonto-sample-" + ticket.uuidString.lowercased())
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    try FileManager.default.copyItem(at: request.url, to: folder.appendingPathComponent("new-video.mov"))
    let data = try JSONSerialization.data(withJSONObject: [
        "version": 1, "type": "result", "command": "check", "status": "compatible",
        "input_path": request.url.path, "preview_id": ticket.uuidString.lowercased(),
        "output_duration_seconds": 4.0, "frames": 96, "preview_times": (0..<96).map { Double($0) / 24.0 },
        "output": ["width": 640, "height": 360, "display_width": 640, "display_height": 360, "bitrate_bps": 40000000]
    ])
    let event = try BackendEvent.decode(data).validated(for: .check, arguments: BackendArguments.comparison(request, ticket: ticket))
    return try ComparisonSample(request: request, ticket: ticket, event: event, root: root)
}

@Test func comparisonSelectionAndLeaseRejectForeignOutput() throws {
    var draft = comparisonDraft()
    draft.edit = ClipEdit(start: 0.5, end: 3.75, speed: 0.5)
    let request = try #require(ComparisonRequest(draft: draft, start: 3.5, seconds: 3))
    #expect(request.edit.start == 2.25 && request.edit.end == 3.75 && request.edit.outputDuration == 3)
    #expect(ComparisonRequest(draft: draft, start: 0, seconds: 5.5) == nil)
    #expect(ComparisonRequest(draft: draft, start: .nan, seconds: 3) == nil)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let original = try Data(contentsOf: request.url)
    var sample: ComparisonSample? = try stagedSample(request, root: root)
    let url = try #require(sample?.url)
    try FileManager.default.moveItem(at: url, to: root.appendingPathComponent("first"))
    try Data("later replacement".utf8).write(to: url)
    sample = nil
    #expect(try Data(contentsOf: url) == Data("later replacement".utf8))
    #expect(try Data(contentsOf: request.url) == original)
}

@Suite(.serialized) @MainActor
struct ComparisonPlaybackTests {
    @Test func comparisonPlayerKeepsOnlyTwoMatchingRendersAndDrainsBothPlayers() async throws {
        LayoutTestSupport.prepareApplication()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let player = ComparisonPlayback()
        let request = try #require(ComparisonRequest(draft: comparisonDraft(), start: 0, seconds: 5))
        for _ in 0..<3 {
            await player.load(try stagedSample(request, root: root)).value
            #expect(player.error == nil)
        }
        player.usePrevious(true)
        #expect(player.previous != nil && player.comparingRenders)
        player.step(true)
        #expect(abs(player.position - 1.0 / 24) < 0.000001)
        player.step(false)
        #expect(player.position == 0)
        player.usePrevious(false)
        player.togglePlayback()
        try await Task.sleep(for: .milliseconds(180))
        player.pause()
        let first = try #require(player.previous?.url)
        let second = try #require(player.sample?.url)
        #expect(player.reference.rate == 0 && player.processed.rate == 0)
        player.close()
        #expect(player.reference.currentItem == nil && player.processed.currentItem == nil)
        #expect(!FileManager.default.fileExists(atPath: first.path) && !FileManager.default.fileExists(atPath: second.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PHONTO_COMPARISON_HELPER"] != nil))
    func packagedComparisonPlaysRealOutput() async throws {
        LayoutTestSupport.prepareApplication()
        let executable = try #require(ProcessInfo.processInfo.environment["PHONTO_COMPARISON_HELPER"])
        let backend = BackendClient(executable: URL(fileURLWithPath: executable))
        var draft = comparisonDraft()
        draft.processing = VideoProcessingOptions(interpolateFps: 120, superResolution: .double, quality: .high)
        let request = try #require(ComparisonRequest(draft: draft, start: 0.25, seconds: 1))
        let player = ComparisonPlayback()
        await player.load(try await VideoPreparationService(backend: backend).compare(request, progress: { _ in })).value
        let path = try #require(player.sample?.url)
        #expect(player.sample?.times.count == 120)
        #expect(player.sample?.plan.width == 1280)
        player.togglePlayback()
        let end = ContinuousClock.now.advanced(by: .seconds(5))
        while player.position < 0.2 && ContinuousClock.now < end && player.error == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(player.error == nil && player.position >= 0.2)
        player.pause()
        #expect(abs(player.reference.currentTime().seconds - player.processed.currentTime().seconds) < 0.08)
        player.close()
        #expect(!FileManager.default.fileExists(atPath: path.path))
        draft.processing = VideoProcessingOptions(interpolateFps: 120)
        draft.edit = ClipEdit(start: 0, end: 1)
        let store = AppStore(client: backend)
        store.drafts = [draft]; store.editorPresented = true
        let mounted = LayoutTestSupport.mount(ComparisonView(store: store, original: draft, start: 0, apply: { _ in })
            .background(Color(nsColor: .windowBackgroundColor)), size: CGSize(width: 856, height: 580))
        defer { LayoutTestSupport.unmount(mounted.window) }
        mounted.host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        await store.analysisTask?.value
        try await Task.sleep(for: .milliseconds(250))
        mounted.host.layoutSubtreeIfNeeded()
        #expect(mounted.host.fittingSize.width <= 858 && mounted.host.fittingSize.height <= 585)
        try LayoutTestSupport.snapshot(mounted.host, name: "compare-render")
    }
}
