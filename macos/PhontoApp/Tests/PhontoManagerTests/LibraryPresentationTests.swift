import AppKit
import Observation
import SwiftUI
import Testing
import PhontoCore
@testable import PhontoManager

private actor LibraryPresentationBackend: WallpaperBackend {
    private(set) var attempts = 0
    func performRequest(_ arguments: [String], expectedCommand: String,
             progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        attempts += 1
        throw BackendFailure(code: "test_unexpected_io", message: "Library presentation fixtures cannot use a backend")
    }
}

@MainActor @Observable private final class LibraryPresentationState {
    var mode: LibraryLayoutMode
    init(mode: LibraryLayoutMode) { self.mode = mode }
}

@MainActor private final class LibraryPresentationFrames {
    var root = CGRect.zero
}

@MainActor private struct LibraryPresentationFixture: View {
    let store: AppStore
    @Bindable var state: LibraryPresentationState
    let frames: LibraryPresentationFrames
    var body: some View {
        LibraryView(store: store, layoutMode: $state.mode)
            .background(Color(nsColor: .windowBackgroundColor))
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames.root = $0 }
    }
}

private func libraryPresentationItems() throws -> [WallpaperItem] {
    try (0..<50).map { index in
        var value: [String: Any] = [
            "id": "presentation-\(index)",
            "name": "Synthetic \(index) — " + String(repeating: "较长壁纸名称 Mountain Evening ", count: index.isMultiple(of: 3) ? 4 : 1),
            "resource_state": index.isMultiple(of: 5) ? "missing" : "ready",
            "selection": index == 1 ? "selected" : index == 2 ? "unknown" : "not_selected",
            "can_delete": index > 2 && !index.isMultiple(of: 7), "can_rename": true,
            "ownership_changed": index.isMultiple(of: 7),
            "storage": ["video_bytes": 240_000_000 + index, "thumbnail_bytes": 12_480, "reclaimable_bytes": 0]
        ]
        if index.isMultiple(of: 2) {
            value["processing"] = ["version": 1, "source_duration_seconds": 180.0,
                "edit": ["start_us": 1_250_000, "end_us": 137_250_000, "speed_num": 1,
                         "speed_den": 2, "tidy": true, "interpolate_fps": 240]]
        }
        // No media paths: thumbnails are placeholders and no private file can be read.
        return try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: value))
    }
}

@MainActor private func libraryPresentationScrollViews(_ view: NSView) -> [NSScrollView] {
    (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(libraryPresentationScrollViews)
}

@MainActor private func settleLibraryPresentation(_ host: NSView) async throws {
    for _ in 0..<6 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(25)) }
}

@MainActor private func libraryVisibleContentRange(_ scroll: NSScrollView) throws -> ClosedRange<CGFloat> {
    let document = try #require(scroll.documentView)
    let clip = scroll.contentView.bounds
    let offset = document.isFlipped ? clip.minY - document.bounds.minY : document.bounds.maxY - clip.maxY
    return offset...(offset + clip.height)
}

@MainActor private func snapshotLibraryPresentation(_ host: NSView, name: String) throws {
    guard let directory = ProcessInfo.processInfo.environment["PHONTO_LAYOUT_OUTPUT_DIRECTORY"] else { return }
    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: bitmap)
    let data = try #require(bitmap.representation(using: .png, properties: [:]))
    let destination = URL(fileURLWithPath: directory).appendingPathComponent("\(name).png")
    try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: destination)
}

@MainActor private final class LibraryPreferenceObservation { var mode: LibraryLayoutMode? }

@MainActor private struct LibraryPreferenceProbe: View {
    @AppStorage(LibraryLayoutMode.preferenceKey) private var mode: LibraryLayoutMode = .grid
    let observation: LibraryPreferenceObservation
    var body: some View {
        Text(mode.rawValue)
            .onAppear { observation.mode = mode }
            .onChange(of: mode) { _, newValue in observation.mode = newValue }
    }
}

@Suite(.serialized) @MainActor struct LibraryPresentationTests {
    @Test func mountedGridAndCompactListFitAndPreserveTheSameDirtyDraft() async throws {
        LayoutTestSupport.prepareApplication()
        for size in [CGSize(width: 690, height: 580), CGSize(width: 1000, height: 760)] {
            let backend = LibraryPresentationBackend(), store = AppStore(client: backend)
            store.items = try libraryPresentationItems()
            #expect(store.beginReorder())
            store.moveReorderItem(id: "presentation-49", before: "presentation-0")
            let draft = try #require(store.reorderDraft)
            let state = LibraryPresentationState(mode: .grid), frames = LibraryPresentationFrames()
            let (host, window) = LayoutTestSupport.mount(LibraryPresentationFixture(store: store, state: state, frames: frames), size: size)
            defer { LayoutTestSupport.unmount(window) }
            for mode in [LibraryLayoutMode.grid, .list, .grid] {
                state.mode = mode
                window.setContentSize(size)
                try await settleLibraryPresentation(host)
                #expect(abs(frames.root.width - size.width) <= 1 && abs(frames.root.height - size.height) <= 1)
                let scroll = try #require(libraryPresentationScrollViews(host).first)
                let document = try #require(scroll.documentView)
                let scrollFrame = host.convert(scroll.bounds, from: scroll)
                #expect(scrollFrame.minX >= -1 && scrollFrame.maxX <= size.width + 1)
                #expect(scrollFrame.minY >= -1 && scrollFrame.maxY <= size.height + 1)
                #expect(document.bounds.height > scroll.contentView.bounds.height)
                #expect(document.bounds.width <= scroll.contentView.bounds.width + 1)
                #expect(store.reorderDraft == draft && store.reorderDirty && store.reorderDrag == nil)
                let collection = try #require(document as? NativeWallpaperCollectionView)
                let layout = try #require(collection.collectionViewLayout as? NativeWallpaperLayout)
                #expect(!collection.visibleItems().isEmpty)
                for index in draft.indices {
                    let frame = try #require(layout.frameForItem(at: index))
                    #expect(frame.width > 0 && frame.height > 0)
                    #expect(frame.minX >= -1 && frame.maxX <= document.bounds.width + 1)
                    if mode == .list { #expect(frame.height >= 76 && frame.height <= 84) }
                }
                try snapshotLibraryPresentation(host, name: "library-\(mode.rawValue)-\(Int(size.width))x\(Int(size.height))")
            }
            #expect(await backend.attempts == 0)
        }
    }

    @Test func changingLayoutKeepsTheScrolledWallpaperVisible() async throws {
        LayoutTestSupport.prepareApplication()
        let backend = LibraryPresentationBackend(), store = AppStore(client: backend)
        store.items = try libraryPresentationItems()
        let state = LibraryPresentationState(mode: .list), frames = LibraryPresentationFrames()
        let (host, window) = LayoutTestSupport.mount(LibraryPresentationFixture(store: store, state: state, frames: frames),
            size: CGSize(width: 1000, height: 760))
        defer { LayoutTestSupport.unmount(window) }
        try await settleLibraryPresentation(host)
        let scroll = try #require(libraryPresentationScrollViews(host).first)
        let document = try #require(scroll.documentView)
        let desiredOffset: CGFloat = 800
        let initialY = document.isFlipped ? desiredOffset : max(0, document.bounds.height - scroll.contentView.bounds.height - desiredOffset)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: initialY))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settleLibraryPresentation(host)
        let visibleRange = try libraryVisibleContentRange(scroll)
        #expect(visibleRange.lowerBound > 0)
        let collection = try #require(document as? NativeWallpaperCollectionView)
        let layout = try #require(collection.collectionViewLayout as? NativeWallpaperLayout)
        let firstVisibleID = try #require(store.items.enumerated().first { index, item in
            guard let frame = layout.frameForItem(at: index) else { return false }
            return frame.maxY > visibleRange.lowerBound && frame.minY < visibleRange.upperBound
        }?.element.id)
        for mode in [LibraryLayoutMode.grid, .list] {
            state.mode = mode
            try await settleLibraryPresentation(host)
            let currentScroll = try #require(libraryPresentationScrollViews(host).first)
            let currentRange = try libraryVisibleContentRange(currentScroll)
            let anchorIndex = try #require(store.items.firstIndex(where: { $0.id == firstVisibleID }))
            let itemFrame = try #require(layout.frameForItem(at: anchorIndex))
            #expect(itemFrame.maxY > currentRange.lowerBound && itemFrame.minY < currentRange.upperBound,
                    "Switching presentation must keep the previous top wallpaper visible")
        }
        #expect(!store.isReordering && store.items.count == 50 && store.reorderDrag == nil)
        #expect(await backend.attempts == 0)
    }

    @Test func unknownSavedLayoutFallsBackToGridWithoutRewritingThePreference() async throws {
        LayoutTestSupport.prepareApplication()
        let suiteName = "local.frank.phonto.tests.library-layout.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("future-unsupported-layout", forKey: LibraryLayoutMode.preferenceKey)
        let observation = LibraryPreferenceObservation()
        let (host, window) = LayoutTestSupport.mount(LibraryPreferenceProbe(observation: observation)
            .defaultAppStorage(defaults), size: CGSize(width: 200, height: 100))
        defer { LayoutTestSupport.unmount(window) }
        try await settleLibraryPresentation(host)
        #expect(observation.mode == .grid)
        #expect(defaults.string(forKey: LibraryLayoutMode.preferenceKey) == "future-unsupported-layout")
        defaults.set(LibraryLayoutMode.list.rawValue, forKey: LibraryLayoutMode.preferenceKey)
        try await settleLibraryPresentation(host)
        #expect(observation.mode == .list)
    }
}
