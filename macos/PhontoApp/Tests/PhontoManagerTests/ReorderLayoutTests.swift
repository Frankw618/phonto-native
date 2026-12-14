import AppKit
import SwiftUI
import Testing
import PhontoCore
@testable import PhontoManager

private struct NoReorderLayoutIO: WallpaperBackend {
    func performRequest(_ arguments: [String], expectedCommand: String, progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        throw BackendFailure(code: "test_unexpected_io", message: "Reorder layout cannot use a real backend")
    }
}

@MainActor private final class ReorderLayoutFrame { var root = CGRect.zero }

@Test @MainActor func actualReorderLibraryFitsBothWindowSizes() async throws {
    LayoutTestSupport.prepareApplication()
    for size in [CGSize(width: 1120, height: 760), CGSize(width: 860, height: 580)] {
        let store = AppStore(client: NoReorderLayoutIO())
        for index in 0..<12 {
            var value: [String: Any] = [
                "id": "layout-\(index)", "name": "较长的壁纸名称 \(index) · 整理帧 · 240 fps",
                "resource_state": "ready", "selection": index == 0 ? "selected" : "not_selected",
                "can_delete": index != 0, "can_rename": true
            ]
            if index.isMultiple(of: 2) {
                value["name"] = "独立标题 \(index)"
                value["processing"] = ["version": 1, "source_duration_seconds": 180.0,
                    "edit": ["start_us": 1250000, "end_us": 137250000, "speed_num": 1, "speed_den": 2,
                             "tidy": true, "interpolate_fps": 240]]
            }
            let data = try JSONSerialization.data(withJSONObject: value)
            store.items.append(try JSONDecoder().decode(WallpaperItem.self, from: data))
        }
        #expect(store.beginReorder())
        store.moveReorderItem(id: "layout-0", before: nil)
        let measured = ReorderLayoutFrame()
        let (host, window) = LayoutTestSupport.mount(ContentView(store: store)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { measured.root = $0 }, size: size)
        defer { LayoutTestSupport.unmount(window) }
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        window.setContentSize(size)
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        #expect(measured.root.width <= size.width + 1 && measured.root.height <= size.height + 1, "Root: \(measured.root); window: \(size)")
        #expect(measured.root.minX >= -1 && measured.root.minY >= -1, "Root: \(measured.root); window: \(size)")
        #expect(store.reorderDraft?.count == 12 && store.reorderDirty)
        if let directory = ProcessInfo.processInfo.environment["PHONTO_LAYOUT_OUTPUT_DIRECTORY"],
           let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let destination = URL(fileURLWithPath: directory).appendingPathComponent("reorder-\(Int(size.width))x\(Int(size.height)).png")
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bitmap.representation(using: .png, properties: [:])?.write(to: destination)
        }
    }
}

@MainActor private func inspectReorderAccessibility(_ element: Any, remaining: inout Int) {
    guard remaining > 0, let accessible = element as? any NSAccessibilityProtocol else { return }
    remaining -= 1
    _ = accessible.accessibilityRole()
    _ = accessible.accessibilityLabel()
    for child in accessible.accessibilityChildren() ?? [] {
        inspectReorderAccessibility(child, remaining: &remaining)
    }
}

@Test @MainActor func mountingAndAccessibilityPrefetchNeverBeginReordering() async throws {
    LayoutTestSupport.prepareApplication()
    let store = AppStore(client: NoReorderLayoutIO())
    for id in ["first", "second", "third"] {
        let data = try JSONSerialization.data(withJSONObject: [
            "id": id, "name": id, "resource_state": "ready", "selection": "not_selected", "can_delete": true
        ])
        store.items.append(try JSONDecoder().decode(WallpaperItem.self, from: data))
    }
    let (host, window) = LayoutTestSupport.mount(ContentView(store: store), size: CGSize(width: 1120, height: 760))
    defer { LayoutTestSupport.unmount(window) }
    for _ in 0..<6 {
        host.layoutSubtreeIfNeeded()
        var remaining = 200
        inspectReorderAccessibility(host, remaining: &remaining)
        try await Task.sleep(for: .milliseconds(20))
        #expect(!store.isReordering && store.reorderDrag == nil && store.canPrepareVideos)
    }
    #expect(store.beginReorder())
    store.moveReorderItem(id: "third", before: "first")
    let payload = try #require(store.beginReorderDrag(id: "second"))
    store.endReorderDrag(token: payload.token) // Escape cancels only this drag.
    #expect(store.reorderDraft == ["third", "first", "second"])
    store.cancelReorder()
    for _ in 0..<3 {
        host.layoutSubtreeIfNeeded()
        var remaining = 200
        inspectReorderAccessibility(host, remaining: &remaining)
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(!store.isReordering && store.reorderDrag == nil)
}
