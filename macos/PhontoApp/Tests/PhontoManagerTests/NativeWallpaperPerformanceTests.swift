import AppKit
import PhontoCore
import Testing
@testable import PhontoManager

/// These are deterministic layout/reuse diagnostics, not a simulation of
/// trackpad momentum or evidence of physical display frame rate.
@Suite(.serialized) @MainActor struct NativeWallpaperPerformanceTests {
    @Test func fastOffsetReversalsKeepGeometryStableAndReuseNativeItems() async throws {
        LayoutTestSupport.prepareApplication()
        var measurements: [[String: Any]] = []
        for count in [50, 200, 500] {
            let items = try (0..<count).map { index in
                try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: [
                    "id": "performance-\(index)", "name": "Synthetic Wallpaper \(index)",
                    "resource_state": "ready", "selection": "not_selected", "can_delete": true
                ]))
            }
            for mode in [LibraryLayoutMode.grid, .list] {
                let controller = NativeWallpaperLibraryController()
                controller.apply(NativeWallpaperLibraryState(items: items, mode: mode))
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                    styleMask: [.titled], backing: .buffered, defer: true)
                window.isReleasedWhenClosed = false
                window.contentViewController = controller
                window.setContentSize(NSSize(width: 1000, height: 700))
                defer { controller.tearDown(); window.contentViewController = nil; window.close() }
                for _ in 0..<3 {
                    controller.view.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(10))
                }
                let collection = controller.collectionView, layout = controller.libraryLayout
                let height = layout.collectionViewContentSize.height
                let lastFrame = try #require(layout.frameForItem(at: count - 1))
                let maximum = max(0, height - controller.scrollView.contentView.bounds.height)
                var identities = Set<ObjectIdentifier>()
                var maximumVisible = 0
                var durations: [Double] = []
                // Large reversals include exact endpoints and uneven offsets.
                let fractions: [CGFloat] = [0, 0.9, 0.1, 0.99, 0.25, 1, 0.5, 0.02, 0.75, 0]
                for pass in 0..<3 {
                    for fraction in fractions {
                        let offset = maximum * fraction
                        let start = ProcessInfo.processInfo.systemUptime
                        controller.scrollView.contentView.scroll(to: NSPoint(x: 0, y: offset))
                        controller.scrollView.reflectScrolledClipView(controller.scrollView.contentView)
                        collection.layoutSubtreeIfNeeded()
                        durations.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                        try await Task.sleep(for: .milliseconds(2))
                        #expect(abs(controller.scrollView.contentView.bounds.minY - offset) < 0.5)
                        #expect(layout.collectionViewContentSize.height == height)
                        #expect(layout.frameForItem(at: count - 1) == lastFrame)
                        let visible = collection.visibleItems()
                        #expect(!visible.isEmpty)
                        maximumVisible = max(maximumVisible, visible.count)
                        identities.formUnion(visible.map(ObjectIdentifier.init))
                        if pass == 0 {
                            // An unchanged SwiftUI update must not reload or replace cells.
                            let before = Set(visible.map(ObjectIdentifier.init))
                            controller.apply(controller.state)
                            #expect(Set(collection.visibleItems().map(ObjectIdentifier.init)) == before)
                        }
                    }
                }
                #expect(maximumVisible <= 16)
                #expect(identities.count < count, "Scrolling must reuse cells instead of allocating one per wallpaper")
                measurements.append(["items": count, "mode": mode.rawValue,
                    "maximum_visible_items": maximumVisible, "observed_reusable_items": identities.count,
                    "synchronous_scroll_mean_ms": durations.reduce(0, +) / Double(durations.count),
                    "synchronous_scroll_max_ms": durations.max() ?? 0, "content_height": height])
            }
        }
        if let directory = ProcessInfo.processInfo.environment["PHONTO_NATIVE_DIAGNOSTICS_DIRECTORY"] {
            let url = URL(fileURLWithPath: directory).appendingPathComponent("native-gallery-reuse.json")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: measurements, options: [.prettyPrinted, .sortedKeys]).write(to: url)
        }
    }
}
