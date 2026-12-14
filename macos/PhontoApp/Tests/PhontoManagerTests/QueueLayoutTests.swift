import AppKit
import SwiftUI
import Testing
import PhontoCore
@testable import PhontoManager

private struct NoLayoutIO: WallpaperBackend {
    func performRequest(_ arguments: [String], expectedCommand: String, progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        throw BackendFailure(code: "test_unexpected_io", message: "Layout fixtures must not call a backend")
    }
}

@MainActor private final class QueueFrames {
    var root = CGRect.zero
    var queue = CGRect.zero
}

@MainActor private struct QueueLayoutFixture: View {
    let store: AppStore
    let frames: QueueFrames
    var body: some View {
        NavigationSplitView {
            Text(L10n.text("ui.library.title")).navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 240)
        } detail: {
            VStack(spacing: 0) {
                QueueView(store: store)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames.queue = $0 }
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames.root = $0 }
    }
}

@Test @MainActor func actualQueueFitsSplitViewportForEmptyBusyAndPausedStates() async throws {
    LayoutTestSupport.prepareApplication()
    for size in [CGSize(width: 1120, height: 760), CGSize(width: 860, height: 580)] {
        for scenario in 0..<3 {
            let store = AppStore(client: NoLayoutIO())
            if scenario > 0 {
                for index in 0..<9 {
                    var draft = VideoDraft(url: URL(fileURLWithPath: "/tmp/layout-only-\(index).mp4"), duration: 12, width: 1920, height: 1080)
                    draft.name = String(repeating: "较长的壁纸名称 ", count: 8)
                    var job = ImportJob(draft: draft, variantID: "layout-\(index)")
                    if index == 0 { job.status = .running; job.stage = L10n.text("ui.stage.transcoding"); job.progress = scenario == 1 ? 0.3 : nil }
                    if index == 1 { job.status = .failed("Synthetic failure"); job.stage = String(repeating: L10n.text("error.validation_failed") + " ", count: 12) }
                    store.queue.jobs.append(job)
                }
                store.queue.paused = scenario == 2
            }
            let frames = QueueFrames()
            let (host, window) = LayoutTestSupport.mount(QueueLayoutFixture(store: store, frames: frames), size: size)
            defer { LayoutTestSupport.unmount(window) }
            for _ in 0..<3 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            // Attaching NavigationSplitView installs its toolbar and can change
            // the window's initial content size. Measure a settled, explicitly
            // resized viewport, just like a user resizing the real window.
            window.setContentSize(size)
            for _ in 0..<2 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
            #expect(frames.root.width > 0 && frames.queue.width > 0 && frames.queue.height > 0)
            #expect(frames.root.height <= size.height + 1)
            #expect(frames.queue.minY >= frames.root.minY - 1)
            #expect(frames.queue.maxY <= frames.root.maxY + 1)
            #expect(frames.queue.minX >= frames.root.minX - 1 && frames.queue.maxX <= frames.root.maxX + 1)
        }
    }
}

@MainActor private func tableViews(in root: NSView) -> [NSTableView] {
    var found: [NSTableView] = []
    if let table = root as? NSTableView { found.append(table) }
    for child in root.subviews { found += tableViews(in: child) }
    return found
}

/// A long queue plus an expanded error banner must never push the split view
/// beyond the window: the sidebar rows, queue header and footer stay visible
/// and the queue keeps scrolling.
@Test @MainActor func expandedFailureDetailsKeepQueueAndSidebarInsideWindow() async throws {
    LayoutTestSupport.prepareApplication()
    let message = "validation_failed: encoded video does not contain both a base and enhancement temporal layer: hvcC=1, VPS=[2], VCL counts=[1440, 0, 0, 0, 0, 0, 0]; staged at /Users/example/Library/Application Support/Phonto/backups/txn-AbCdEf/new-video.mov (source: /Volumes/素材/动态壁纸/示例人物 4K 120fps 循环 无缝 v2 最终版.mp4)"
    let failure = BackendFailure(code: "validation_failed", message: message, backupID: "txn-AbCdEf",
                                 detail: "The encoded video has only a base temporal layer.",
                                 detailKey: "backend.detail.missing_encoded_temporal_layers")
    let detail = failure.localizedDetail ?? failure.message
    for (size, expanded) in [(CGSize(width: 1120, height: 760), true), (CGSize(width: 860, height: 580), true), (CGSize(width: 860, height: 580), false)] {
        let store = AppStore(client: NoLayoutIO())
        store.page = .queue
        for index in 0..<41 {
            var draft = VideoDraft(url: URL(fileURLWithPath: "/tmp/layout-only-\(index).mp4"), duration: 60, width: 3840, height: 2160)
            draft.name = "示例 壁纸 \(index)"
            var job = ImportJob(draft: draft, variantID: "layout-\(index)")
            if index == 1 {
                job.status = .failed(failure.userMessage)
                job.stage = failure.userMessage
                job.failureDetail = detail
            } else if index < 10 {
                job.status = .imported; job.stage = L10n.text("job.imported")
            }
            store.queue.jobs.append(job)
        }
        store.failure = failure
        store.failureDetailsExpanded = expanded
        let frames = QueueFrames()
        let (host, window) = LayoutTestSupport.mount(ContentView(store: store)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames.root = $0 }, size: size)
        defer { LayoutTestSupport.unmount(window) }
        for _ in 0..<3 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        window.setContentSize(size)
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        let label = "\(Int(size.width))x\(Int(size.height)) expanded=\(expanded)"
        #expect(frames.root.height <= size.height + 1 && frames.root.minY >= -1, "\(label): root \(frames.root)")
        let tables = tableViews(in: host)
        #expect(tables.count >= 2, "\(label): sidebar and queue lists expected, found \(tables.count)")
        for table in tables {
            let scroll = try #require(table.enclosingScrollView)
            let frame = host.convert(scroll.bounds, from: scroll)
            #expect(frame.minY >= -1 && frame.maxY <= size.height + 1, "\(label): list frame \(frame) escapes the window")
        }
        let queueTable = try #require(tables.max { $0.numberOfRows < $1.numberOfRows })
        #expect(queueTable.numberOfRows == 41, "\(label): queue rows \(queueTable.numberOfRows)")
        let queueScroll = try #require(queueTable.enclosingScrollView)
        let document = try #require(queueScroll.documentView)
        #expect(document.frame.height > queueScroll.contentView.bounds.height + 1, "\(label): queue must still scroll")
        if expanded && size.width == 860 {
            try LayoutTestSupport.snapshot(host, name: "queue-expanded-860x580")
        }
    }
}
