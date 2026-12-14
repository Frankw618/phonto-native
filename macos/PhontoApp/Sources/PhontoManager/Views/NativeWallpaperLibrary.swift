import AppKit
import PhontoCore
import SwiftUI

/// SwiftUI owns application state; this boundary transfers values and stable IDs,
/// never scroll offsets, measured card frames, or native index paths.
struct NativeWallpaperLibrary: NSViewControllerRepresentable {
    let store: AppStore
    let mode: LibraryLayoutMode

    func makeNSViewController(context: Context) -> NativeWallpaperLibraryController {
        let controller = NativeWallpaperLibraryController()
        updateNSViewController(controller, context: context)
        return controller
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsViewController: NativeWallpaperLibraryController,
                     context: Context) -> CGSize? {
        // A scrolling surface fills its proposal; its document's fitting height
        // must never become the SwiftUI window's minimum height.
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 600, height: 400))
    }

    func updateNSViewController(_ controller: NativeWallpaperLibraryController, context: Context) {
        controller.beginDrag = { payload in
            guard store.activateReorderDrag(payload) else { return nil }
            return snapshot
        }
        controller.commitDrop = { payload, before in
            guard store.performReorderDrop(payload, before: before) else { return nil }
            return snapshot
        }
        controller.endDrag = { store.endReorderDrag(token: $0) }
        controller.onAction = { [weak controller] action, id, anchor in
            guard let item = store.items.first(where: { $0.id == id }) else { return }
            switch action {
            case .preview:
                if item.hasPlayableMedia { store.previewItem = item }
            case .favorite: if store.mayMutate { store.organization.favorite(item.id) }
            case .collections: store.openCollections(for: item)
            case .reprocess: store.chooseOriginal(for: item)
            case .rename: store.beginRename(item)
            case .delete: store.beginDeletion(item)
            case .settings: store.openSystemWallpaper()
            case .confirmOwnership: store.prepareAdoption(item)
            case .resources: store.openResourceMaintenance(ids: [id])
            case .storage: controller?.showStorage(item: item, relativeTo: anchor)
            }
        }
        controller.apply(snapshot)
    }

    private var snapshot: NativeWallpaperLibraryState {
        NativeWallpaperLibraryState(items: store.filteredItems, mode: mode,
            canDrag: store.canBeginReorder || store.canSaveReorder,
            canMutate: store.mayMutate, thumbnailGeneration: store.thumbnailGeneration,
            canMaintainResources: store.canOpenResourceMaintenance,
            catalogCompatibility: store.catalogCompatibility,
            activeDrag: store.reorderDrag, favorites: store.organization.favorites)
    }

    static func dismantleNSViewController(_ controller: NativeWallpaperLibraryController, coordinator: ()) {
        controller.tearDown()
    }
}

struct NativeWallpaperLibraryState: Equatable {
    var items: [WallpaperItem] = []
    var mode: LibraryLayoutMode = .grid
    var canDrag = false
    var canMutate = false
    var thumbnailGeneration = LibraryThumbnailCache.defaultGeneration
    var canMaintainResources = false
    var catalogCompatibility = CatalogCompatibility.unknown
    var activeDrag: ReorderDragPayload?
    var favorites = Set<String>()
}

/// Owns the entire native viewport. AppKit provides reuse and drag lifecycle;
/// edge and overflow scrolling share one session-scoped periodic driver.
@MainActor final class NativeWallpaperLibraryController: NSViewController, NSCollectionViewDataSource, NSCollectionViewDelegate {
    let scrollView = NativeWallpaperScrollView()
    let collectionView = NativeWallpaperCollectionView()
    let libraryLayout = NativeWallpaperLayout()
    private(set) var state = NativeWallpaperLibraryState()
    var beginDrag: ((ReorderDragPayload) -> NativeWallpaperLibraryState?)?
    var commitDrop: ((ReorderDragPayload, String?) -> NativeWallpaperLibraryState?)?
    var endDrag: ((UUID) -> Void)?
    var onAction: ((NativeWallpaperAction, String, NSView) -> Void)?

    private let itemIdentifier = NSUserInterfaceItemIdentifier("wallpaper")
    private let gapIdentifier = NSUserInterfaceItemIdentifier("wallpaper-insertion-gap")
    private var offeredToken = UUID()
    private(set) var activePayload: ReorderDragPayload?
    private var activeSourceIndex: Int?
    private weak var sourceSession: NSDraggingSession?
    private var scrollTimer: Timer?
    private var lastTick: TimeInterval = 0
    private var storagePopover: NSPopover?

    override func loadView() {
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = .init()
        collectionView.backgroundColors = [.clear]
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = false
        collectionView.collectionViewLayout = libraryLayout
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(NativeWallpaperItem.self, forItemWithIdentifier: itemIdentifier)
        collectionView.register(NativeWallpaperInsertionIndicator.self,
            forSupplementaryViewOfKind: NSCollectionView.elementKindInterItemGapIndicator,
            withIdentifier: gapIdentifier)
        collectionView.registerForDraggedTypes([ReorderDragPayload.pasteboardType])
        collectionView.setDraggingSourceOperationMask(.move, forLocal: true)
        collectionView.setDraggingSourceOperationMask([], forLocal: false)
        collectionView.autoresizingMask = [.width]
        collectionView.onDoubleClick = { [weak self] index in
            guard let self, self.state.items.indices.contains(index) else { return }
            self.onAction?(.preview, self.state.items[index].id, self.collectionView)
        }
        scrollView.documentView = collectionView
        view = scrollView
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let width = scrollView.contentView.bounds.width
        if collectionView.frame.width != width {
            collectionView.setFrameSize(NSSize(width: width, height: collectionView.frame.height))
            libraryLayout.invalidateLayout()
        }
    }

    func apply(_ newState: NativeWallpaperLibraryState) {
        _ = view
        guard state != newState else { return }
        let old = state
        let itemsChanged = old.items != newState.items
        let modeChanged = old.mode != newState.mode
        let anchor = modeChanged ? topVisibleID() : nil
        state = newState
        if let activePayload {
            if newState.activeDrag != activePayload || !newState.canDrag {
                finishDrag()
            } else if itemsChanged {
                activeSourceIndex = validatedSourceIndex(for: activePayload.id, in: newState.items)
                if activeSourceIndex == nil { finishDrag() }
            }
        }
        libraryLayout.mode = newState.mode
        collectionView.setAccessibilityIdentifier("wallpaper-library-\(newState.mode.rawValue)")
        if itemsChanged || modeChanged {
            storagePopover?.close()
            collectionView.reloadData()
            collectionView.layoutSubtreeIfNeeded()
            if let anchor, let index = newState.items.firstIndex(where: { $0.id == anchor }) {
                collectionView.scrollToItems(at: [IndexPath(item: index, section: 0)], scrollPosition: .top)
            }
        } else if old.canMutate != newState.canMutate || old.canMaintainResources != newState.canMaintainResources ||
                    old.favorites != newState.favorites || old.catalogCompatibility != newState.catalogCompatibility ||
                    old.thumbnailGeneration != newState.thumbnailGeneration {
            for index in collectionView.indexPathsForVisibleItems() {
                if let item = collectionView.item(at: index) as? NativeWallpaperItem { configure(item, at: index) }
            }
        }
        updateSourceAppearance()
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { state.items.count }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: itemIdentifier, for: indexPath) as! NativeWallpaperItem
        configure(item, at: indexPath)
        return item
    }

    func collectionView(_ collectionView: NSCollectionView,
                        viewForSupplementaryElementOfKind kind: NSCollectionView.SupplementaryElementKind,
                        at indexPath: IndexPath) -> NSView {
        collectionView.makeSupplementaryView(ofKind: kind, withIdentifier: gapIdentifier, for: indexPath)
    }

    private func configure(_ item: NativeWallpaperItem, at index: IndexPath) {
        guard state.items.indices.contains(index.item) else { return }
        let model = state.items[index.item]
        item.configure(item: model, mode: state.mode, canMutate: state.canMutate,
            thumbnailGeneration: state.thumbnailGeneration, canMaintainResources: state.canMaintainResources,
            catalogCompatibility: state.catalogCompatibility, favorite: state.favorites.contains(model.id)) { [weak self] action, id, anchor in
                self?.onAction?(action, id, anchor)
            }
        item.view.alphaValue = activePayload?.id == model.id ? 0.45 : 1
    }

    func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem, forRepresentedObjectAt indexPath: IndexPath) {
        (item as? NativeWallpaperItem)?.cancelThumbnail()
    }

    func collectionView(_ collectionView: NSCollectionView, willDisplay item: NSCollectionViewItem, forRepresentedObjectAt indexPath: IndexPath) {
        (item as? NativeWallpaperItem)?.resumeThumbnail()
    }

    func collectionView(_ collectionView: NSCollectionView, canDragItemsAt indexPaths: Set<IndexPath>, with event: NSEvent) -> Bool {
        state.canDrag && indexPaths.count == 1
    }

    func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
        guard state.canDrag, state.items.indices.contains(indexPath.item) else { return nil }
        // A provider query is read-only. Only willBegin activates the draft.
        return ReorderDragPayload(id: state.items[indexPath.item].id, token: offeredToken).pasteboardWriter()
    }

    func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession,
                        willBeginAt screenPoint: NSPoint, forItemsAt indexPaths: Set<IndexPath>) {
        guard indexPaths.count == 1, let index = indexPaths.first,
              state.items.indices.contains(index.item) else { return }
        let payload = ReorderDragPayload(id: state.items[index.item].id, token: offeredToken)
        sourceSession = session
        if activate(payload) { startScrolling() }
    }

    /// The synchronous source boundary also lets diagnostics exercise the real
    /// store draft transition without synthesizing a physical mouse gesture.
    @discardableResult func activate(_ payload: ReorderDragPayload) -> Bool {
        guard state.canDrag, payload.token == offeredToken,
              let sourceIndex = validatedSourceIndex(for: payload.id, in: state.items),
              let next = beginDrag?(payload), next.activeDrag == payload else { return false }
        activePayload = payload
        activeSourceIndex = sourceIndex
        apply(next)
        return activePayload == payload && activeSourceIndex != nil
    }

    func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession,
                        endedAt screenPoint: NSPoint, dragOperation operation: NSDragOperation) {
        guard sourceSession === session else { return }
        finishDrag()
    }

    func collectionView(_ collectionView: NSCollectionView, validateDrop draggingInfo: NSDraggingInfo,
                        proposedIndexPath proposed: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                        dropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
        guard authorized(draggingInfo), let destination = destination(atWindowPoint: draggingInfo.draggingLocation) else { return [] }
        proposed.pointee = IndexPath(item: destination.index, section: 0) as NSIndexPath
        dropOperation.pointee = .before
        return .move
    }

    func collectionView(_ collectionView: NSCollectionView, acceptDrop draggingInfo: NSDraggingInfo,
                        indexPath: IndexPath, dropOperation: NSCollectionView.DropOperation) -> Bool {
        guard authorized(draggingInfo), let payload = activePayload,
              let destination = destination(atWindowPoint: draggingInfo.draggingLocation),
              let next = commitDrop?(payload, destination.beforeID) else { return false }
        // This uses the drop event's location, synchronously. No delayed payload
        // callback is allowed to sample a mouse which has already moved away.
        finishDrag()
        apply(next)
        return true
    }

    private func authorized(_ info: NSDraggingInfo) -> Bool {
        guard let source = info.draggingSource as? NSCollectionView, source === collectionView,
              let activePayload, state.canDrag, state.activeDrag == activePayload,
              ReorderDragPayload.readFrom(pasteboard: info.draggingPasteboard) == activePayload else { return false }
        return true
    }

    struct Destination: Equatable {
        let index: Int
        let beforeID: String?
    }

    func destination(atWindowPoint point: CGPoint) -> Destination? {
        guard let activePayload, state.activeDrag == activePayload, let activeSourceIndex else { return nil }
        let local = collectionView.convert(point, from: nil)
        guard scrollView.contentView.documentVisibleRect.contains(local),
              let raw = libraryLayout.insertionIndex(at: local),
              let index = LibraryOrder.changedInsertionIndex(sourceIndex: activeSourceIndex,
                  proposedIndex: raw, itemCount: state.items.count) else { return nil }
        return Destination(index: index, beforeID: index < state.items.count ? state.items[index].id : nil)
    }

    /// Snapshot work, never hover work. A duplicate or missing source cannot
    /// leave a cached index authorizing a different wallpaper after refresh.
    private func validatedSourceIndex(for id: String, in items: [WallpaperItem]) -> Int? {
        var seen = Set<String>()
        var sourceIndex: Int?
        for (index, item) in items.enumerated() {
            guard seen.insert(item.id).inserted else { return nil }
            if item.id == id { sourceIndex = index }
        }
        return sourceIndex
    }

    private func topVisibleID() -> String? {
        let rect = scrollView.contentView.documentVisibleRect
        let index = libraryLayout.layoutAttributesForElements(in: rect).compactMap { $0.indexPath?.item }.min()
        return index.flatMap { state.items.indices.contains($0) ? state.items[$0].id : nil }
    }

    private func startScrolling() {
        scrollTimer?.invalidate()
        guard let token = activePayload?.token else { return }
        lastTick = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            let valid = MainActor.assumeIsolated {
                guard let self, self.activePayload?.token == token else { return false }
                self.scrollDuringDrag(screenPoint: NSEvent.mouseLocation, now: ProcessInfo.processInfo.systemUptime)
                return true
            }
            if !valid { timer.invalidate() }
        }
        timer.tolerance = 0.002
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .eventTracking)
        scrollTimer = timer
    }

    func scrollDuringDrag(screenPoint: CGPoint, now: TimeInterval) {
        guard let activePayload else { return }
        guard state.activeDrag == activePayload, let window = view.window else { finishDrag(); return }
        let elapsed = now - lastTick
        lastTick = now
        let pointer = collectionView.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        let viewport = scrollView.contentView.documentVisibleRect
        // Tolerate a small vertical overshoot without changing the in-window
        // curve. The policy still excludes the sidebar; drop eligibility stays
        // limited to the visible collection in destination(atWindowPoint:).
        let scrollBounds = window.frame.insetBy(dx: 0, dy: -48)
        let allowed = collectionView.convert(window.convertFromScreen(scrollBounds), from: nil)
        let velocity = NativeWallpaperAutoscroll.velocity(pointer: pointer, viewport: viewport, allowedBounds: allowed)
        guard velocity != 0 else { return }
        let offset = scrollView.contentView.bounds.origin
        let next = NativeWallpaperAutoscroll.nextOffset(current: offset.y, velocity: velocity, elapsed: elapsed,
            minimum: 0, maximum: max(0, libraryLayout.collectionViewContentSize.height - viewport.height))
        guard next != offset.y else { return }
        scrollView.contentView.scroll(to: CGPoint(x: offset.x, y: next))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func updateSourceAppearance() {
        for index in collectionView.indexPathsForVisibleItems() where state.items.indices.contains(index.item) {
            collectionView.item(at: index)?.view.alphaValue = activePayload?.id == state.items[index.item].id ? 0.45 : 1
        }
    }

    func finishDrag() {
        scrollTimer?.invalidate()
        scrollTimer = nil
        sourceSession = nil
        activeSourceIndex = nil
        offeredToken = UUID()
        if let payload = activePayload {
            activePayload = nil
            endDrag?(payload.token)
            updateSourceAppearance()
        }
    }

    func showStorage(item: WallpaperItem, relativeTo anchor: NSView) {
        storagePopover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: StorageDetailsView(item: item))
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxX)
        storagePopover = popover
    }

    func tearDown() {
        finishDrag()
        storagePopover?.close()
        storagePopover = nil
        for item in collectionView.visibleItems() { (item as? NativeWallpaperItem)?.cancelThumbnail() }
        beginDrag = nil; commitDrop = nil; endDrag = nil; onAction = nil
    }
}

/// The single timer above owns edge scrolling, including the header overflow.
/// Prevent AppKit's event-driven autoscroll from competing with that driver.
@MainActor final class NativeWallpaperScrollView: NSScrollView {
    override func autoscroll(with event: NSEvent) -> Bool { false }
}

@MainActor final class NativeWallpaperCollectionView: NSCollectionView {
    var onDoubleClick: ((Int) -> Void)?
    override func autoscroll(with event: NSEvent) -> Bool { false }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2, let index = indexPathForItem(at: convert(event.locationInWindow, from: nil)) {
            onDoubleClick?(index.item)
        } else {
            super.mouseDown(with: event)
        }
    }
}
