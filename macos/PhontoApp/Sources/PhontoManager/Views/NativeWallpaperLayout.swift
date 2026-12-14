import AppKit

/// Exact single-section layout. Item geometry depends only on width, count and
/// presentation mode; moving the clip origin never changes document geometry.
@MainActor final class NativeWallpaperLayout: NSCollectionViewLayout {
    var mode: LibraryLayoutMode = .grid {
        didSet { if mode != oldValue { invalidateLayout() } }
    }

    private struct Key: Equatable {
        let width: CGFloat
        let count: Int
        let mode: LibraryLayoutMode
    }
    private var key: Key?
    private var frames: [CGRect] = []
    private var contentSize = CGSize.zero
    private var columns = 1
    private var itemWidth: CGFloat = 0
    private var itemHeight = NativeWallpaperItem.gridHeight
    private var rowGap: CGFloat = 24
    private let horizontalInset: CGFloat = 24
    private let topInset: CGFloat = 8
    private let bottomInset: CGFloat = 24
    private let columnGap: CGFloat = 20
    private let indicatorWidth: CGFloat = 3

    override func prepare() {
        super.prepare()
        guard let collectionView else { return }
        let width = collectionView.bounds.width
        let count = collectionView.numberOfSections > 0 ? collectionView.numberOfItems(inSection: 0) : 0
        guard width.isFinite, width > 0 else {
            key = nil; frames = []; contentSize = .zero
            return
        }
        let next = Key(width: width, count: count, mode: mode)
        guard key != next else { return }
        key = next
        let available = max(0, width - horizontalInset * 2)
        if mode == .grid {
            columns = max(1, Int(floor((available + columnGap) / (225 + columnGap))))
            itemWidth = min(330, max(0, (available - CGFloat(columns - 1) * columnGap) / CGFloat(columns)))
            itemHeight = NativeWallpaperItem.gridHeight
            rowGap = 24
        } else {
            columns = 1
            itemWidth = available
            itemHeight = NativeWallpaperItem.listHeight
            rowGap = 8
        }
        frames = (0..<count).map { index in
            CGRect(x: horizontalInset + CGFloat(index % columns) * (itemWidth + columnGap),
                   y: topInset + CGFloat(index / columns) * (itemHeight + rowGap),
                   width: itemWidth, height: itemHeight)
        }
        let rows = count == 0 ? 0 : (count - 1) / columns + 1
        let height = topInset + CGFloat(rows) * itemHeight + CGFloat(max(0, rows - 1)) * rowGap + bottomInset
        contentSize = CGSize(width: width, height: height)
    }

    override var collectionViewContentSize: NSSize { contentSize }

    func frameForItem(at index: Int) -> CGRect? {
        guard frames.indices.contains(index) else { return nil }
        return frames[index]
    }

    /// The returned value is the native insert-before index in 0...itemCount.
    /// Source removal/no-op normalization belongs to the ordering coordinator.
    func insertionIndex(at point: CGPoint) -> Int? {
        guard key != nil, point.x.isFinite, point.y.isFinite,
              point.x >= 0, point.x <= contentSize.width else { return nil }
        guard let first = frames.first, let last = frames.last else { return 0 }
        if point.y <= first.minY { return 0 }
        if point.y >= last.maxY { return frames.count }
        if mode == .list {
            let slot = Int(floor((point.y - topInset + itemHeight / 2 + rowGap) / (itemHeight + rowGap)))
            return min(frames.count, max(0, slot))
        }
        let lastRow = (frames.count - 1) / columns
        let row = min(lastRow, max(0, Int(floor((point.y - topInset + rowGap / 2) / (itemHeight + rowGap)))))
        let rowStart = row * columns
        let rowCount = min(columns, frames.count - rowStart)
        let slot = Int(floor((point.x - horizontalInset + itemWidth / 2 + columnGap) / (itemWidth + columnGap)))
        return rowStart + min(rowCount, max(0, slot))
    }

    /// Same-row gaps have one centered cue. A row boundary belongs to the next
    /// row's leading edge; only the end sentinel uses the final trailing edge.
    func gapFrame(before index: Int) -> CGRect? {
        guard key != nil, (0...frames.count).contains(index) else { return nil }
        guard !frames.isEmpty else {
            return CGRect(x: horizontalInset, y: topInset - indicatorWidth / 2,
                          width: itemWidth, height: indicatorWidth)
        }
        if index == frames.count {
            let last = frames[index - 1]
            return mode == .list
                ? CGRect(x: last.minX, y: last.maxY - indicatorWidth / 2, width: last.width, height: indicatorWidth)
                : CGRect(x: last.maxX - indicatorWidth / 2, y: last.minY, width: indicatorWidth, height: last.height)
        }
        let item = frames[index]
        if mode == .list {
            let y = index == 0 ? item.minY : (frames[index - 1].maxY + item.minY) / 2
            return CGRect(x: item.minX, y: y - indicatorWidth / 2, width: item.width, height: indicatorWidth)
        }
        let x = index % columns == 0 ? item.minX : (frames[index - 1].maxX + item.minX) / 2
        return CGRect(x: x - indicatorWidth / 2, y: item.minY, width: indicatorWidth, height: item.height)
    }

    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        guard !frames.isEmpty else { return [] }
        let query = rect.intersection(CGRect(origin: .zero, size: contentSize))
        guard !query.isNull, !query.isEmpty else { return [] }
        let lastRow = (frames.count - 1) / columns
        let first = min(lastRow, max(0, Int(floor((query.minY - topInset) / (itemHeight + rowGap)))))
        let last = min(lastRow, max(0, Int(floor((query.maxY - topInset) / (itemHeight + rowGap)))))
        var result: [NSCollectionViewLayoutAttributes] = []
        result.reserveCapacity((last - first + 1) * columns)
        for index in (first * columns)..<min(frames.count, (last + 1) * columns) where frames[index].intersects(query) {
            let attributes = NSCollectionViewLayoutAttributes(forItemWith: IndexPath(item: index, section: 0))
            attributes.frame = frames[index]
            result.append(attributes)
        }
        return result
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        guard indexPath.section == 0, let frame = frameForItem(at: indexPath.item) else { return nil }
        let attributes = NSCollectionViewLayoutAttributes(forItemWith: indexPath)
        attributes.frame = frame
        return attributes
    }

    override func layoutAttributesForInterItemGap(before indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        guard indexPath.section == 0, let frame = gapFrame(before: indexPath.item) else { return nil }
        let attributes = NSCollectionViewLayoutAttributes(forInterItemGapBefore: indexPath)
        attributes.frame = frame
        return attributes
    }

    override func layoutAttributesForDropTarget(at pointInCollectionView: NSPoint) -> NSCollectionViewLayoutAttributes? {
        guard let index = insertionIndex(at: pointInCollectionView) else { return nil }
        return layoutAttributesForInterItemGap(before: IndexPath(item: index, section: 0))
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        guard newBounds.width.isFinite else { return false }
        return key?.width != newBounds.width
    }
}

/// Pointer, viewport and allowed bounds share one top-left-origin coordinate
/// space. Overflow outside the viewport is allowed only within the caller's
/// scroll bounds and the wallpaper pane's horizontal extent.
enum NativeWallpaperAutoscroll {
    static func velocity(pointer: CGPoint, viewport: CGRect, allowedBounds: CGRect,
                         topEdgeZone: CGFloat = 48, maximumSpeed: CGFloat = 720) -> CGFloat {
        guard pointer.x.isFinite, pointer.y.isFinite, valid(viewport), valid(allowedBounds),
              topEdgeZone.isFinite, topEdgeZone > 0, maximumSpeed.isFinite, maximumSpeed > 0,
              pointer.x >= max(viewport.minX, allowedBounds.minX),
              pointer.x <= min(viewport.maxX, allowedBounds.maxX),
              pointer.y >= allowedBounds.minY, pointer.y <= allowedBounds.maxY else { return 0 }
        if pointer.y <= viewport.minY { return -maximumSpeed }
        if pointer.y >= viewport.maxY { return maximumSpeed }
        let topZone = min(topEdgeZone, viewport.height / 2)
        let top = pointer.y - viewport.minY, bottom = viewport.maxY - pointer.y
        if top < topZone { let depth = 1 - top / topZone; return -maximumSpeed * depth * depth }
        // Keep the accepted top behavior. The bottom needs more pointer travel:
        // normally 120 points, with its final 12 points at a stable maximum.
        // Short viewports scale both regions together, never below the legacy
        // effective band or beyond half the viewport, so the edges cannot overlap.
        let bottomZone = min(120, max(topZone, viewport.height / 4))
        let plateau = bottomZone / 10
        if bottom < bottomZone {
            let depth = min(1, (bottomZone - bottom) / (bottomZone - plateau))
            return maximumSpeed * depth * depth
        }
        return 0
    }

    static func nextOffset(current: CGFloat, velocity: CGFloat, elapsed: TimeInterval,
                           minimum: CGFloat, maximum: CGFloat) -> CGFloat {
        guard current.isFinite, minimum.isFinite, maximum.isFinite else { return current.isFinite ? current : 0 }
        let upper = max(minimum, maximum)
        let current = min(upper, max(minimum, current))
        guard velocity.isFinite, elapsed.isFinite, elapsed > 0 else { return current }
        return min(upper, max(minimum, current + velocity * CGFloat(min(elapsed, 0.1))))
    }

    private static func valid(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite && rect.origin.y.isFinite && rect.width.isFinite && rect.height.isFinite &&
        rect.width > 0 && rect.height > 0
    }
}
