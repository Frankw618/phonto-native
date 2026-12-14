import AppKit
import SwiftUI
import Testing
import PhontoCore
@testable import PhontoManager

private actor NoStorageLayoutIO: WallpaperBackend {
    private(set) var attempts = 0
    func performRequest(_ arguments: [String], expectedCommand: String,
             progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        attempts += 1
        throw BackendFailure(code: "test_unexpected_io", message: "Storage layout fixtures cannot use a backend")
    }
}

@MainActor private final class StorageLayoutFrame { var root = CGRect.zero }

private func storageLayoutItems() throws -> [WallpaperItem] {
    // Invented paths only. No fixture reads a personal library or source video.
    let directory = "/tmp/phonto-storage-layout-only/" + String(repeating: "synthetic-long-folder-示例素材/", count: 8)
    let variants: [[String: Any]] = [
        ["name": "海边日出 · 管理副本", "video_path": directory + "wallpaper-video.mov",
         "thumbnail_path": directory + "wallpaper-thumbnail.png",
         "storage": ["video_bytes": 1_180_000_000, "thumbnail_bytes": 132_480, "reclaimable_bytes": 0]],
        ["name": String(repeating: "很长的壁纸名称与处理信息 ", count: 5), "selection": "selected", "can_delete": false,
         "storage": ["video_bytes": 384_000_000, "thumbnail_bytes": 84_000, "reclaimable_bytes": 0],
         "processing": ["version": 1, "source_duration_seconds": 180.0,
             "edit": ["start_us": 1_250_000, "end_us": 137_250_000, "speed_num": 1,
                      "speed_den": 2, "tidy": true, "interpolate_fps": 240]]],
        ["name": "视频缺失，仅剩缩略图", "resource_state": "missing",
         "thumbnail_path": "/tmp/phonto-storage-layout-only/remaining-thumbnail.png",
         "storage": ["video_bytes": 0, "thumbnail_bytes": 132_480, "reclaimable_bytes": 0]],
        ["name": "旧版本条目，大小尚未知"],
        ["name": "不安全资源，不展示路径", "resource_state": "unsafe", "can_delete": false,
         "video_path": NSNull(), "thumbnail_path": NSNull()],
        ["name": "零字节管理副本", "resource_state": "missing",
         "storage": ["video_bytes": 0, "thumbnail_bytes": 0, "reclaimable_bytes": 0]]
    ]
    return try variants.enumerated().map { index, variant in
        var value: [String: Any] = ["id": "storage-layout-\(index)", "resource_state": "ready",
                                    "selection": "not_selected", "can_delete": true, "can_rename": true,
                                    "video_path": "/tmp/phonto-storage-layout-only/video-\(index).mov",
                                    "thumbnail_path": "/tmp/phonto-storage-layout-only/thumbnail-\(index).png"]
        value.merge(variant) { _, new in new }
        return try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: value))
    }
}

@MainActor private func storageScrollViews(_ root: NSView) -> [NSScrollView] {
    (root as? NSScrollView).map { [$0] } ?? root.subviews.flatMap(storageScrollViews)
}

@MainActor private func settleStorageLayout(_ host: NSView) async throws {
    for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(30)) }
}

@Suite(.serialized) @MainActor struct StorageLayoutTests {
    @Test func libraryStorageFitsActualWindowSizes() async throws {
        LayoutTestSupport.prepareApplication()
        for size in [CGSize(width: 860, height: 580), CGSize(width: 1120, height: 760), CGSize(width: 1440, height: 900)] {
            let backend = NoStorageLayoutIO(), frames = StorageLayoutFrame()
            let store = AppStore(client: backend)
            store.items = try storageLayoutItems()
            let (host, window) = LayoutTestSupport.mount(ContentView(store: store)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames.root = $0 }, size: size)
            defer { LayoutTestSupport.unmount(window) }
            try await settleStorageLayout(host)
            window.setContentSize(size)
            try await settleStorageLayout(host)
            #expect(abs(frames.root.width - size.width) <= 1 && abs(frames.root.height - size.height) <= 1)
            let scrollViews = storageScrollViews(host)
            #expect(scrollViews.count >= 2, "The sidebar and actual library must both be mounted")
            for scroll in scrollViews {
                let frame = host.convert(scroll.bounds, from: scroll)
                #expect(frame.minX >= -1 && frame.maxX <= size.width + 1)
                #expect(frame.minY >= -1 && frame.maxY <= size.height + 1)
            }
            #expect(store.items.count == 6 && store.deleteCandidate == nil)
            let attempts = await backend.attempts
            #expect(attempts == 0)
            if size.width <= 1120 {
                try LayoutTestSupport.snapshot(host, name: "library-\(Int(size.width))x\(Int(size.height))")
            }
        }
    }

    @Test func storageDetailsKeepLongPathsWithinBoundedPopover() async throws {
        LayoutTestSupport.prepareApplication()
        for item in try storageLayoutItems() where item.id != "storage-layout-1" {
            let frames = StorageLayoutFrame()
            let (host, window) = LayoutTestSupport.mount(StorageDetailsView(item: item)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames.root = $0 },
                size: CGSize(width: 400, height: 520))
            defer { LayoutTestSupport.unmount(window) }
            try await settleStorageLayout(host)
            #expect(frames.root.width == 400 && frames.root.height <= 520 && frames.root.height > 100)
            let scroll = try #require(storageScrollViews(host).first)
            #expect(scroll.bounds.width <= 360 && scroll.bounds.height <= 280)
            if let document = scroll.documentView {
                #expect(document.frame.width <= scroll.contentView.bounds.width + 1,
                        "Long synthetic paths must wrap instead of forcing horizontal overflow")
            }
        }
    }
}
