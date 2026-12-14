import AppKit
import Foundation
import SwiftUI
import Testing
import PhontoCore
@testable import PhontoManager

private actor NativeLibraryBackend: WallpaperBackend {
    private(set) var attempts = 0
    func performRequest(_ arguments: [String], expectedCommand: String,
             progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        attempts += 1
        throw BackendFailure(code: "test_unexpected_io", message: "Native library fixtures cannot access a backend")
    }
}

@MainActor private func nativeLibraryCollection(in view: NSView) -> NativeWallpaperCollectionView? {
    if let collection = view as? NativeWallpaperCollectionView { return collection }
    for child in view.subviews {
        if let collection = nativeLibraryCollection(in: child) { return collection }
    }
    return nil
}

@MainActor private func settleNativeLibrary(_ host: NSView) async throws {
    for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
}

@MainActor private final class NativeLibraryMount {
    let backend: NativeLibraryBackend
    let store: AppStore
    let host: NSView
    let window: NSWindow
    let defaults: UserDefaults
    let suiteName: String

    init(mode: LibraryLayoutMode = .grid, search: String = "",
         automation: AutomationViewModel = AutomationViewModel()) throws {
        LayoutTestSupport.prepareApplication()
        let backend = NativeLibraryBackend()
        self.backend = backend
        let store = AppStore(client: backend)
        self.store = store
        store.items = try (0..<50).map { index in
            try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: [
                "id": "native-\(index)", "name": "Synthetic wallpaper \(index)",
                "resource_state": "ready", "selection": "not_selected", "can_delete": true, "can_rename": true
            ]))
        }
        store.search = search
        let suiteName = "local.frank.phonto.tests.native-library.\(UUID().uuidString)"
        self.suiteName = suiteName
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        self.defaults = defaults
        defaults.set(mode.rawValue, forKey: LibraryLayoutMode.preferenceKey)
        let mounted = LayoutTestSupport.mount(ContentView(store: store, automation: automation, loadAutomationOnAppear: false)
            .defaultAppStorage(defaults), size: CGSize(width: 1280, height: 760))
        host = mounted.host
        window = mounted.window
    }

    func controller() throws -> NativeWallpaperLibraryController {
        let collection = try #require(nativeLibraryCollection(in: host))
        return try #require(collection.dataSource as? NativeWallpaperLibraryController)
    }

    func close() {
        (try? controller())?.finishDrag()
        LayoutTestSupport.unmount(window)
        defaults.removePersistentDomain(forName: suiteName)
    }
}

@MainActor private func offeredNativePayload(_ controller: NativeWallpaperLibraryController, index: Int) throws -> ReorderDragPayload {
    let writer = try #require(controller.collectionView(controller.collectionView,
        pasteboardWriterForItemAt: IndexPath(item: index, section: 0)) as? NSPasteboardItem)
    let data = try #require(writer.data(forType: ReorderDragPayload.pasteboardType))
    return try #require(ReorderDragPayload.decode(data))
}

@MainActor private final class NativeLibraryDraggingInfo: NSObject, NSDraggingInfo {
    var draggingDestinationWindow: NSWindow?
    var draggingSourceOperationMask: NSDragOperation = .move
    var draggingLocation: NSPoint
    var draggedImageLocation: NSPoint { draggingLocation }
    nonisolated var draggedImage: NSImage? { nil }
    let draggingPasteboard: NSPasteboard
    var draggingSource: Any?
    var draggingSequenceNumber: Int = 1
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight = .none

    init(window: NSWindow, source: Any?, pasteboard: NSPasteboard, point: CGPoint) {
        draggingDestinationWindow = window
        draggingSource = source
        draggingPasteboard = pasteboard
        draggingLocation = point
    }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    nonisolated override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions, for view: NSView?,
        classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
        using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    func resetSpringLoading() {}
}

@Suite(.serialized) @MainActor struct NativeWallpaperLibraryTests {
    @Test(arguments: LibraryLayoutMode.allCases)
    func locationWarningKeepsSidebarAndLibraryVisibleAfterReorderCancellation(mode: LibraryLayoutMode) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let automation = AutomationViewModel(directory: directory)
        let mounted = try NativeLibraryMount(mode: mode, automation: automation)
        defer { mounted.close() }
        let store = catalogReadyFixture(mounted.store)
        let host = mounted.host
        let originalIDs = store.items.map(\.id)
        let expiry = Date(timeIntervalSince1970: 1_765_769_640)
            .formatted(.dateTime.locale(AppLanguage.current.locale).month().day().hour().minute())

        func sidebar(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView, table.numberOfRows == LibraryPage.allCases.count { return table }
            for child in view.subviews {
                if let table = sidebar(in: child) { return table }
            }
            return nil
        }

        // The rows can still exist in the accessibility tree entirely above the window.
        func checkVisible() async throws -> CGFloat {
            try await settleNativeLibrary(host)
            let table = try #require(sidebar(in: host))
            let bounds = host.bounds.insetBy(dx: -1, dy: -1)
            for row in 0..<table.numberOfRows {
                let rect = host.convert(table.rect(ofRow: row), from: table)
                #expect(!rect.isEmpty && bounds.contains(rect), "Sidebar row \(row): \(rect) in \(bounds)")
            }
            let scroll = try mounted.controller().scrollView
            let viewport = host.convert(scroll.bounds, from: scroll)
            #expect(!viewport.isEmpty && bounds.contains(viewport), "Library: \(viewport) in \(bounds)")
            return viewport.minY
        }

        try await settleNativeLibrary(host)
        for size in [CGSize(width: 1280, height: 850), CGSize(width: 860, height: 580)] {
            mounted.window.setContentSize(size)
            automation.libraryLocationWarning = nil
            let normalTop = try await checkVisible()
            #expect(host.bounds.size == size)
            automation.libraryLocationWarning = L10n.format("automation.location_cache_until", expiry)
            let warningTop = try await checkVisible()
            #expect(warningTop > normalTop)
            try #require(store.beginReorder())
            _ = try await checkVisible()
            store.cancelReorder()
            let restoredTop = try await checkVisible()
            #expect(abs(restoredTop - warningTop) < 1)
            try LayoutTestSupport.snapshot(host, name: "cancel-reorder-\(mode.rawValue)-\(Int(size.width))")
        }
        #expect(store.items.map(\.id) == originalIDs)
        #expect(await mounted.backend.attempts == 0)
    }

    @Test func allGridColumnsAndGapsResolveStableIDsInsideTheActualSplitPaneAfterScrolling() async throws {
        let mounted = try NativeLibraryMount()
        defer { mounted.close() }
        try await settleNativeLibrary(mounted.host)
        mounted.window.setContentSize(CGSize(width: 1280, height: 760))
        try await settleNativeLibrary(mounted.host)
        let controller = try mounted.controller()
        let source = try offeredNativePayload(controller, index: 49)
        #expect(controller.activate(source))
        try await settleNativeLibrary(mounted.host)
        controller.libraryLayout.prepare()
        let first = try #require(controller.libraryLayout.frameForItem(at: 0))
        let columns = (0..<50).prefix { controller.libraryLayout.frameForItem(at: $0)?.minY == first.minY }.count
        #expect(columns >= 3)
        let rowStart = try #require(controller.libraryLayout.frameForItem(at: columns))
        controller.scrollView.contentView.scroll(to: CGPoint(x: 0, y: rowStart.minY))
        controller.scrollView.reflectScrolledClipView(controller.scrollView.contentView)
        #expect(controller.scrollView.contentView.bounds.minY > 0)
        let pane = mounted.host.convert(controller.scrollView.bounds, from: controller.scrollView)
        #expect(pane.minX > 100)
        #expect(controller.scrollView.contentView.bounds.width < mounted.host.bounds.width - 100)

        for index in columns..<(columns * 2) {
            let frame = try #require(controller.libraryLayout.frameForItem(at: index))
            for (fraction, expected) in [(CGFloat(0.25), index), (CGFloat(0.75), index + 1)] {
                let point = CGPoint(x: frame.minX + frame.width * fraction, y: frame.midY)
                let windowPoint = controller.collectionView.convert(point, to: nil)
                let destination = try #require(controller.destination(atWindowPoint: windowPoint))
                #expect(destination.beforeID == "native-\(expected)" && destination.index == expected)
            }
            if index + 1 < columns * 2 {
                let next = try #require(controller.libraryLayout.frameForItem(at: index + 1))
                let gap = CGPoint(x: (frame.maxX + next.minX) / 2, y: frame.midY)
                let destination = try #require(controller.destination(atWindowPoint: controller.collectionView.convert(gap, to: nil)))
                #expect(destination.beforeID == "native-\(index + 1)")
            }
        }
        #expect(mounted.store.reorderDraft == mounted.store.items.map(\.id))
        #expect(await mounted.backend.attempts == 0)
    }

    @Test func providerIsReadOnlyAndNativeActivationClearsSearchWithoutLosingTheCompleteOrder() async throws {
        let mounted = try NativeLibraryMount(search: "wallpaper 49")
        defer { mounted.close() }
        try await settleNativeLibrary(mounted.host)
        let controller = try mounted.controller()
        #expect(controller.state.items.map(\.id) == ["native-49"])
        let payload = try offeredNativePayload(controller, index: 0)
        #expect(!mounted.store.isReordering && mounted.store.reorderDrag == nil)
        #expect(mounted.store.search == "wallpaper 49")
        #expect(!controller.activate(ReorderDragPayload(id: payload.id, token: UUID())))
        #expect(!mounted.store.isReordering)
        #expect(controller.activate(payload))
        #expect(mounted.store.search.isEmpty && controller.state.items.count == 50)
        #expect(mounted.store.reorderDraft == mounted.store.items.map(\.id))
        let first = try #require(controller.libraryLayout.frameForItem(at: 0))
        let point = controller.collectionView.convert(CGPoint(x: first.minX + first.width * 0.25,
            y: first.minY + first.height * 0.25), to: nil)
        // The offered source was filtered index zero but is now index 49. A
        // stale cached index would incorrectly treat the first slot as a no-op.
        #expect(controller.destination(atWindowPoint: point)?.beforeID == "native-0")
        controller.finishDrag()
        #expect(mounted.store.reorderDrag == nil && controller.activePayload == nil)
        #expect(!controller.activate(payload))
        #expect(mounted.store.reorderDraft == mounted.store.items.map(\.id))
        #expect(await mounted.backend.attempts == 0)
    }

    @Test func nativeActivationRejectsDuplicateIDsBeforeBeginningAStoreDraft() throws {
        LayoutTestSupport.prepareApplication()
        let controller = NativeWallpaperLibraryController()
        defer { controller.tearDown() }
        let item = try JSONDecoder().decode(WallpaperItem.self, from: Data(
            #"{"id":"duplicate","name":"Synthetic","resource_state":"ready","selection":"not_selected","can_delete":true}"#.utf8))
        controller.apply(NativeWallpaperLibraryState(items: [item, item], canDrag: true))
        var beginCalls = 0
        controller.beginDrag = { _ in beginCalls += 1; return nil }
        let payload = try offeredNativePayload(controller, index: 0)
        #expect(!controller.activate(payload))
        #expect(beginCalls == 0 && controller.activePayload == nil)
    }

    @Test func invalidExpandedOrChangedNativeSnapshotsRevokeTheCachedSource() throws {
        LayoutTestSupport.prepareApplication()
        let items = try ["a", "b", "c"].map { id in
            try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: [
                "id": id, "name": "Synthetic \(id)", "resource_state": "ready",
                "selection": "not_selected", "can_delete": true
            ]))
        }
        for duringActivation in [true, false] {
            for invalidItems in [[items[1], items[2]], [items[0], items[0]], [items[0], items[1], items[1]]] {
                let controller = NativeWallpaperLibraryController()
                defer { controller.tearDown() }
                controller.apply(NativeWallpaperLibraryState(items: items, canDrag: true))
                let payload = try offeredNativePayload(controller, index: 0)
                var endedTokens: [UUID] = []
                controller.endDrag = { endedTokens.append($0) }
                controller.beginDrag = { offered in
                    NativeWallpaperLibraryState(items: duringActivation ? invalidItems : items,
                        canDrag: true, activeDrag: offered)
                }
                let activated = controller.activate(payload)
                if duringActivation {
                    #expect(!activated)
                } else {
                    #expect(activated)
                    var next = controller.state
                    next.items = invalidItems
                    controller.apply(next)
                }
                #expect(controller.activePayload == nil)
                #expect(endedTokens == [payload.token])
                #expect(controller.destination(atWindowPoint: CGPoint(x: 30, y: 30)) == nil)
                #expect(!controller.activate(payload))
            }
        }
    }

    @Test(arguments: LibraryLayoutMode.allCases)
    func nativeDropRejectsForeignAndStaleSourcesAndUsesTheReleaseLocation(mode: LibraryLayoutMode) async throws {
        let mounted = try NativeLibraryMount(mode: mode)
        defer { mounted.close() }
        try await settleNativeLibrary(mounted.host)
        let controller = try mounted.controller()
        let payload = try offeredNativePayload(controller, index: 49)
        #expect(controller.activate(payload))
        try await settleNativeLibrary(mounted.host)
        let frame = try #require(controller.libraryLayout.frameForItem(at: 1))
        let point = controller.collectionView.convert(CGPoint(x: frame.minX + frame.width * 0.25,
            y: frame.minY + frame.height * 0.25), to: nil)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let writer = try #require(payload.pasteboardWriter())
        #expect(pasteboard.writeObjects([writer]))
        let info = NativeLibraryDraggingInfo(window: mounted.window, source: NSCollectionView(), pasteboard: pasteboard, point: point)
        #expect(!controller.collectionView(controller.collectionView, acceptDrop: info,
            indexPath: IndexPath(item: 0, section: 0), dropOperation: .before))
        #expect(controller.activePayload == payload)
        info.draggingSource = controller.collectionView
        pasteboard.clearContents()
        let stale = try #require(ReorderDragPayload(id: payload.id, token: UUID()).pasteboardWriter())
        #expect(pasteboard.writeObjects([stale]))
        #expect(!controller.collectionView(controller.collectionView, acceptDrop: info,
            indexPath: IndexPath(item: 0, section: 0), dropOperation: .before))
        pasteboard.clearContents()
        let freshWriter = try #require(payload.pasteboardWriter())
        #expect(pasteboard.writeObjects([freshWriter]))
        var proposed = IndexPath(item: 0, section: 0) as NSIndexPath
        var operation = NSCollectionView.DropOperation.on
        let validated = controller.collectionView(controller.collectionView, validateDrop: info,
            proposedIndexPath: &proposed, dropOperation: &operation)
        #expect(validated == .move && operation == .before)
        #expect((proposed as IndexPath).item == 1)
        // The supplied stale index is intentionally different. The native event
        // location is the acceptance authority, not a later global mouse sample.
        #expect(controller.collectionView(controller.collectionView, acceptDrop: info,
            indexPath: IndexPath(item: 0, section: 0), dropOperation: .on))
        #expect(mounted.store.reorderDraft?.prefix(3).elementsEqual(["native-0", "native-49", "native-1"]) == true)
        #expect(mounted.store.reorderDrag == nil && controller.activePayload == nil)
        #expect(!controller.collectionView(controller.collectionView, acceptDrop: info,
            indexPath: IndexPath(item: 1, section: 0), dropOperation: .before))
        #expect(await mounted.backend.attempts == 0)
    }

    @Test(arguments: LibraryLayoutMode.allCases)
    func nativeHeaderAndBottomScrollWhileSidebarOutsideAndCancelledSessionsDoNot(mode: LibraryLayoutMode) async throws {
        let mounted = try NativeLibraryMount(mode: mode)
        defer { mounted.close() }
        try await settleNativeLibrary(mounted.host)
        let controller = try mounted.controller()
        let payload = try offeredNativePayload(controller, index: 49)
        #expect(controller.activate(payload))
        try await settleNativeLibrary(mounted.host)
        let clip = controller.scrollView.contentView
        clip.scroll(to: CGPoint(x: 0, y: 600))
        controller.scrollView.reflectScrolledClipView(clip)
        let visible = clip.documentVisibleRect
        let middleWindow = controller.collectionView.convert(CGPoint(x: visible.midX, y: visible.midY), to: nil)
        let middleScreen = mounted.window.convertPoint(toScreen: middleWindow)
        let title = CGPoint(x: middleScreen.x, y: mounted.window.frame.maxY - 12)
        let bottomWindow = controller.collectionView.convert(CGPoint(x: visible.midX, y: visible.maxY - 1), to: nil)
        let bottom = mounted.window.convertPoint(toScreen: bottomWindow)
        let sidebar = mounted.window.convertPoint(toScreen: CGPoint(x: mounted.window.contentLayoutRect.minX + 60,
            y: mounted.window.convertPoint(fromScreen: title).y))
        var time = ProcessInfo.processInfo.systemUptime + 0.1
        let initial = clip.bounds.minY
        controller.scrollDuringDrag(screenPoint: title, now: time)
        #expect(clip.bounds.minY < initial)
        let afterUp = clip.bounds.minY
        time += 0.1
        controller.scrollDuringDrag(screenPoint: bottom, now: time)
        #expect(clip.bounds.minY > afterUp)
        let stationary = clip.bounds.minY
        time += 0.1
        controller.scrollDuringDrag(screenPoint: sidebar, now: time)
        #expect(clip.bounds.minY == stationary)
        time += 0.1
        controller.scrollDuringDrag(screenPoint: CGPoint(x: mounted.window.frame.maxX + 10, y: title.y), now: time)
        #expect(clip.bounds.minY == stationary)
        #expect(controller.destination(atWindowPoint: mounted.window.convertPoint(fromScreen: title)) == nil)
        controller.finishDrag()
        time += 0.1
        controller.scrollDuringDrag(screenPoint: bottom, now: time)
        #expect(clip.bounds.minY == stationary)
        #expect(mounted.store.reorderDraft == mounted.store.items.map(\.id))
        #expect(await mounted.backend.attempts == 0)
    }

    @Test(arguments: LibraryLayoutMode.allCases)
    func nativeWindowOverflowContinuesForFortyEightPointsAndStopsOutsideThePaneCorridor(mode: LibraryLayoutMode) async throws {
        let mounted = try NativeLibraryMount(mode: mode)
        defer { mounted.close() }
        try await settleNativeLibrary(mounted.host)
        let controller = try mounted.controller()
        let payload = try offeredNativePayload(controller, index: 49)
        #expect(controller.activate(payload))
        try await settleNativeLibrary(mounted.host)
        let clip = controller.scrollView.contentView
        clip.scroll(to: CGPoint(x: 0, y: 600))
        controller.scrollView.reflectScrolledClipView(clip)
        let visible = clip.documentVisibleRect
        let center = mounted.window.convertPoint(toScreen: controller.collectionView.convert(
            CGPoint(x: visible.midX, y: visible.midY), to: nil))
        let sidebarX = mounted.window.convertPoint(toScreen: CGPoint(
            x: mounted.window.contentLayoutRect.minX + 60, y: 0)).x
        let rightX = mounted.window.frame.maxX + 1
        let pixel = 1 / max(1, mounted.window.backingScaleFactor)
        var time = ProcessInfo.processInfo.systemUptime

        for top in [true, false] {
            for distance: CGFloat in [1, 48, 49] {
                clip.scroll(to: CGPoint(x: 0, y: 600))
                controller.scrollView.reflectScrolledClipView(clip)
                time += 0.2
                controller.scrollDuringDrag(screenPoint: center, now: time)
                let initial = clip.bounds.minY
                let point = CGPoint(x: center.x, y: top
                    ? mounted.window.frame.maxY + distance
                    : mounted.window.frame.minY - distance)
                controller.scrollDuringDrag(screenPoint: point, now: time + 0.1)
                let change = clip.bounds.minY - initial
                let expected: CGFloat = distance <= 48 ? (top ? -72 : 72) : 0
                #expect(abs(change - expected) <= pixel,
                    "A 100 ms overflow step must be full speed through 48 points, then stop")
            }
            for x in [sidebarX, rightX] {
                clip.scroll(to: CGPoint(x: 0, y: 600))
                controller.scrollView.reflectScrolledClipView(clip)
                time += 0.2
                controller.scrollDuringDrag(screenPoint: center, now: time)
                let initial = clip.bounds.minY
                let point = CGPoint(x: x, y: top ? mounted.window.frame.maxY + 1 : mounted.window.frame.minY - 1)
                controller.scrollDuringDrag(screenPoint: point, now: time + 0.1)
                #expect(clip.bounds.minY == initial,
                    "Overflow extends vertically only; the sidebar and horizontal outside remain excluded")
            }
        }
        controller.finishDrag()
        let stopped = clip.bounds.minY
        controller.scrollDuringDrag(screenPoint: CGPoint(x: center.x, y: mounted.window.frame.maxY + 1), now: time + 1)
        #expect(clip.bounds.minY == stopped && controller.activePayload == nil)
        #expect(mounted.store.reorderDraft == mounted.store.items.map(\.id))
        #expect(await mounted.backend.attempts == 0)
    }

    @Test(arguments: LibraryLayoutMode.allCases)
    func nativeWindowOverflowIsScrollOnlyAndAValidDropStillWorksAfterReentry(mode: LibraryLayoutMode) async throws {
        let mounted = try NativeLibraryMount(mode: mode)
        defer { mounted.close() }
        try await settleNativeLibrary(mounted.host)
        let controller = try mounted.controller()
        let payload = try offeredNativePayload(controller, index: 49)
        #expect(controller.activate(payload))
        try await settleNativeLibrary(mounted.host)
        let originalDraft = mounted.store.reorderDraft
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let writer = try #require(payload.pasteboardWriter())
        #expect(pasteboard.writeObjects([writer]))
        let visible = controller.scrollView.contentView.documentVisibleRect
        let center = mounted.window.convertPoint(toScreen: controller.collectionView.convert(
            CGPoint(x: visible.midX, y: visible.midY), to: nil))
        let info = NativeLibraryDraggingInfo(window: mounted.window, source: controller.collectionView,
            pasteboard: pasteboard, point: .zero)
        for top in [true, false] {
            for distance: CGFloat in [1, 48, 49] {
                let point = CGPoint(x: center.x, y: top
                    ? mounted.window.frame.maxY + distance
                    : mounted.window.frame.minY - distance)
                info.draggingLocation = mounted.window.convertPoint(fromScreen: point)
                var proposed = IndexPath(item: 0, section: 0) as NSIndexPath
                var operation = NSCollectionView.DropOperation.on
                let validation = controller.collectionView(controller.collectionView, validateDrop: info,
                    proposedIndexPath: &proposed, dropOperation: &operation)
                #expect(validation.isEmpty)
                #expect(!controller.collectionView(controller.collectionView, acceptDrop: info,
                    indexPath: IndexPath(item: 0, section: 0), dropOperation: .before))
                #expect(mounted.store.reorderDraft == originalDraft && controller.activePayload == payload)
            }
        }
        let clip = controller.scrollView.contentView
        clip.scroll(to: .zero)
        controller.scrollView.reflectScrolledClipView(clip)
        let frame = try #require(controller.libraryLayout.frameForItem(at: 1))
        info.draggingLocation = controller.collectionView.convert(CGPoint(
            x: frame.minX + frame.width * 0.25, y: frame.minY + frame.height * 0.25), to: nil)
        #expect(controller.collectionView(controller.collectionView, acceptDrop: info,
            indexPath: IndexPath(item: 1, section: 0), dropOperation: .before))
        #expect(mounted.store.reorderDraft?.prefix(3).elementsEqual(["native-0", "native-49", "native-1"]) == true)
        #expect(controller.activePayload == nil && mounted.store.reorderDrag == nil)
        #expect(await mounted.backend.attempts == 0)
    }

    @Test(arguments: LibraryLayoutMode.allCases)
    func nativeLowSpeedAutoscrollPreservesFractionalProgressAcrossSixtySteps(mode: LibraryLayoutMode) async throws {
        let mounted = try NativeLibraryMount(mode: mode)
        defer { mounted.close() }
        try await settleNativeLibrary(mounted.host)
        let controller = try mounted.controller()
        let payload = try offeredNativePayload(controller, index: 49)
        #expect(controller.activate(payload))
        try await settleNativeLibrary(mounted.host)
        let clip = controller.scrollView.contentView
        clip.scroll(to: CGPoint(x: 0, y: 600))
        controller.scrollView.reflectScrolledClipView(clip)
        let visible = clip.documentVisibleRect
        #expect(visible.height > 240)
        let center = mounted.window.convertPoint(toScreen: controller.collectionView.convert(
            CGPoint(x: visible.midX, y: visible.midY), to: nil))
        let edge = mounted.window.convertPoint(toScreen: controller.collectionView.convert(
            CGPoint(x: visible.midX, y: visible.maxY - 100), to: nil))

        // Twenty points inside the approved 120-point band, with its final
        // 12-point plateau, is 720 * (20 / 108)^2 = 24.691358... points/second.
        // Every 60 Hz request is sub-point; check the real NSClipView rather
        // than assuming those fractions survive a pure arithmetic calculation.
        let expectedProgress: CGFloat = 720 * (20.0 / 108) * (20.0 / 108)
        let startTime = ProcessInfo.processInfo.systemUptime
        controller.scrollDuringDrag(screenPoint: center, now: startTime)
        let initial = clip.bounds.minY
        var previous = initial
        for step in 1...60 {
            controller.scrollDuringDrag(screenPoint: edge, now: startTime + Double(step) / 60)
            let current = clip.bounds.minY
            #expect(current >= previous)
            previous = current
        }
        let actualProgress = clip.bounds.minY - initial
        let backingPixel = 1 / max(1, mounted.window.backingScaleFactor)
        print("Native low-speed scroll mode=\(mode.rawValue) expected=\(expectedProgress) actual=\(actualProgress) tolerance=\(backingPixel)")
        #expect(actualProgress > 0)
        #expect(abs(actualProgress - expectedProgress) <= backingPixel,
                "Sub-point scroll steps must neither stall nor accumulate pixel-rounding bias")
        let stopped = clip.bounds.minY
        controller.scrollDuringDrag(screenPoint: center, now: startTime + 1.1)
        #expect(clip.bounds.minY == stopped)
        #expect(mounted.store.reorderDraft == mounted.store.items.map(\.id))
        #expect(await mounted.backend.attempts == 0)
    }

    @Test(arguments: LibraryLayoutMode.allCases)
    func cancellingTheStoreDraftRevokesNativeDropAndScrollingWithoutChangingSavedItems(mode: LibraryLayoutMode) async throws {
        let mounted = try NativeLibraryMount(mode: mode)
        defer { mounted.close() }
        try await settleNativeLibrary(mounted.host)
        let controller = try mounted.controller()
        let original = mounted.store.items
        let payload = try offeredNativePayload(controller, index: 49)
        #expect(controller.activate(payload))
        mounted.store.moveReorderItem(id: payload.id, before: "native-0")
        #expect(mounted.store.reorderDirty)
        controller.apply(NativeWallpaperLibraryState(items: mounted.store.filteredItems, mode: mode,
            canDrag: mounted.store.canSaveReorder, canMutate: mounted.store.mayMutate,
            thumbnailGeneration: mounted.store.thumbnailGeneration, activeDrag: mounted.store.reorderDrag))

        mounted.store.cancelReorder(resumeQueue: false)
        controller.apply(NativeWallpaperLibraryState(items: mounted.store.filteredItems, mode: mode,
            canDrag: mounted.store.canBeginReorder, canMutate: mounted.store.mayMutate,
            thumbnailGeneration: mounted.store.thumbnailGeneration, activeDrag: mounted.store.reorderDrag))
        #expect(controller.activePayload == nil && mounted.store.reorderDrag == nil)
        #expect(!mounted.store.isReordering && mounted.store.items == original)
        #expect(controller.state.items == original)
        #expect(!controller.activate(payload))

        let point = controller.collectionView.convert(CGPoint(x: 40, y: 20), to: nil)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let writer = try #require(payload.pasteboardWriter())
        #expect(pasteboard.writeObjects([writer]))
        let info = NativeLibraryDraggingInfo(window: mounted.window, source: controller.collectionView,
            pasteboard: pasteboard, point: point)
        #expect(controller.destination(atWindowPoint: point) == nil)
        #expect(!controller.collectionView(controller.collectionView, acceptDrop: info,
            indexPath: IndexPath(item: 0, section: 0), dropOperation: .before))
        let clip = controller.scrollView.contentView
        let offset = clip.bounds.origin
        let screen = mounted.window.convertPoint(toScreen: point)
        controller.scrollDuringDrag(screenPoint: CGPoint(x: screen.x, y: mounted.window.frame.maxY - 12),
            now: ProcessInfo.processInfo.systemUptime + 0.2)
        #expect(clip.bounds.origin == offset)
        #expect(mounted.store.items == original && mounted.store.reorderDraft == nil)
        #expect(await mounted.backend.attempts == 0)
    }
}
