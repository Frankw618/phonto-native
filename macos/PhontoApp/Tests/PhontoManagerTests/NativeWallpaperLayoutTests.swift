import AppKit
import Testing
@testable import PhontoManager

@MainActor private final class NativeLayoutTestSource: NSObject, NSCollectionViewDataSource {
    var count: Int
    init(count: Int) { self.count = count }
    func numberOfSections(in collectionView: NSCollectionView) -> Int { 1 }
    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { count }
    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = NSCollectionViewItem()
        item.view = NSView()
        return item
    }
}

@MainActor private final class NativeLayoutFixture {
    let source: NativeLayoutTestSource
    let collection: NSCollectionView
    let layout = NativeWallpaperLayout()
    init(width: CGFloat = 1090, count: Int = 41, mode: LibraryLayoutMode = .grid) {
        LayoutTestSupport.prepareApplication()
        source = NativeLayoutTestSource(count: count)
        collection = NSCollectionView(frame: CGRect(x: 0, y: 0, width: width, height: 700))
        collection.dataSource = source
        layout.mode = mode
        collection.collectionViewLayout = layout
        collection.reloadData()
        layout.prepare()
    }
}

@Test @MainActor func nativeGridHasExactAdaptiveFramesAndFinalPartialRow() throws {
    let fixture = NativeLayoutFixture()
    #expect(fixture.layout.frameForItem(at: 0) == CGRect(x: 24, y: 8, width: 245.5, height: 344))
    #expect(fixture.layout.frameForItem(at: 1) == CGRect(x: 289.5, y: 8, width: 245.5, height: 344))
    #expect(fixture.layout.frameForItem(at: 4) == CGRect(x: 24, y: 376, width: 245.5, height: 344))
    #expect(fixture.layout.frameForItem(at: 40) == CGRect(x: 24, y: 3688, width: 245.5, height: 344))
    #expect(fixture.layout.collectionViewContentSize == CGSize(width: 1090, height: 4056))
    #expect(fixture.layout.frameForItem(at: -1) == nil && fixture.layout.frameForItem(at: 41) == nil)
    let actual = try #require(fixture.layout.layoutAttributesForItem(at: IndexPath(item: 40, section: 0)))
    #expect(actual.frame == fixture.layout.frameForItem(at: 40))
}

@Test @MainActor func nativeListIsOneFixedRowPerItemAndPreservesOrder() {
    let fixture = NativeLayoutFixture(width: 670, count: 3, mode: .list)
    #expect(fixture.layout.frameForItem(at: 0) == CGRect(x: 24, y: 8, width: 622, height: 80))
    #expect(fixture.layout.frameForItem(at: 1) == CGRect(x: 24, y: 96, width: 622, height: 80))
    #expect(fixture.layout.frameForItem(at: 2) == CGRect(x: 24, y: 184, width: 622, height: 80))
    #expect(fixture.layout.collectionViewContentSize == CGSize(width: 670, height: 288))
    fixture.layout.mode = .grid
    fixture.layout.prepare()
    #expect(fixture.layout.frameForItem(at: 2) == CGRect(x: 24, y: 376, width: 301, height: 344))
}

@Test @MainActor func nativeLayoutUsesWidthCountModeButNeverScrollOffsetAsGeometryInputs() throws {
    let fixture = NativeLayoutFixture()
    let frame = try #require(fixture.layout.frameForItem(at: 20))
    #expect(!fixture.layout.shouldInvalidateLayout(forBoundsChange: CGRect(x: 0, y: 2000, width: 1090, height: 700)))
    #expect(!fixture.layout.shouldInvalidateLayout(forBoundsChange: CGRect(x: 0, y: 0, width: 1090, height: 400)))
    #expect(fixture.layout.shouldInvalidateLayout(forBoundsChange: CGRect(x: 0, y: 0, width: 670, height: 700)))
    fixture.collection.setBoundsOrigin(CGPoint(x: 0, y: 2000))
    fixture.layout.prepare()
    #expect(fixture.layout.frameForItem(at: 20) == frame)
    fixture.collection.setFrameSize(CGSize(width: 670, height: 700))
    fixture.layout.prepare()
    #expect(fixture.layout.frameForItem(at: 20)?.minY == 3688)
    fixture.source.count = 5
    fixture.collection.reloadData()
    fixture.layout.prepare()
    #expect(fixture.layout.frameForItem(at: 5) == nil)
    #expect(fixture.layout.collectionViewContentSize.height == 1112)
}

@Test @MainActor func nativeGridRejectsOutsidePaneButAcceptsAdjacentHalvesAndWhitespace() throws {
    let fixture = NativeLayoutFixture()
    let first = try #require(fixture.layout.frameForItem(at: 0))
    let second = try #require(fixture.layout.frameForItem(at: 1))
    for x in [first.midX + 1, first.maxX, (first.maxX + second.minX) / 2, second.minX, second.midX - 1] {
        #expect(fixture.layout.insertionIndex(at: CGPoint(x: x, y: 60)) == 1)
    }
    #expect(fixture.layout.insertionIndex(at: CGPoint(x: 900, y: 0)) == 0)
    #expect(fixture.layout.insertionIndex(at: CGPoint(x: 1000, y: 3900)) == 41)
    #expect(fixture.layout.insertionIndex(at: CGPoint(x: 24, y: 5000)) == 41)
    #expect(fixture.layout.insertionIndex(at: CGPoint(x: -1, y: 60)) == nil)
    #expect(fixture.layout.insertionIndex(at: CGPoint(x: 1091, y: 60)) == nil)
    #expect(fixture.layout.insertionIndex(at: CGPoint(x: CGFloat.nan, y: 60)) == nil)
}

@Test @MainActor func nativeGridRowWrapAndEndHaveOneCanonicalGap() throws {
    let fixture = NativeLayoutFixture()
    #expect(fixture.layout.insertionIndex(at: CGPoint(x: 1080, y: 60)) == 4)
    #expect(fixture.layout.insertionIndex(at: CGPoint(x: 24, y: 400)) == 4)
    let wrap = try #require(fixture.layout.gapFrame(before: 4))
    #expect(wrap.midX == 24 && wrap.minY == 376 && wrap.height == 344)
    let sameRow = try #require(fixture.layout.gapFrame(before: 1))
    #expect(sameRow.midX == 279.5 && sameRow.minY == 8)
    let end = try #require(fixture.layout.gapFrame(before: 41))
    #expect(end.midX == 269.5 && end.minY == 3688)
    #expect(fixture.layout.gapFrame(before: -1) == nil && fixture.layout.gapFrame(before: 42) == nil)
}

@Test @MainActor func nativeListHitTestingUsesVerticalHalvesAndHorizontalGap() throws {
    let fixture = NativeLayoutFixture(width: 670, count: 3, mode: .list)
    for y in [CGFloat(49), 88, 92, 96, 135] {
        #expect(fixture.layout.insertionIndex(at: CGPoint(x: 300, y: y)) == 1)
    }
    #expect(fixture.layout.insertionIndex(at: CGPoint(x: 300, y: 136)) == 2)
    let gap = try #require(fixture.layout.gapFrame(before: 1))
    #expect(gap.midY == 92 && gap.minX == 24 && gap.width == 622)
    #expect(fixture.layout.gapFrame(before: 3)?.midY == 264)
}

@Test @MainActor func nativeDropAttributesExposeBuiltInInterItemGapCategory() throws {
    let fixture = NativeLayoutFixture()
    let gap = try #require(fixture.layout.layoutAttributesForDropTarget(at: CGPoint(x: 279.5, y: 60)))
    #expect(gap.representedElementCategory == .interItemGap)
    #expect(gap.indexPath == IndexPath(item: 1, section: 0))
    #expect(gap.frame == fixture.layout.gapFrame(before: 1))
    #expect(fixture.layout.layoutAttributesForInterItemGap(before: IndexPath(item: 0, section: 1)) == nil)
}

@Test @MainActor func nativeVisibleRangeQueriesReturnOnlyIntersectingRowsEvenForLargeLibraries() throws {
    let fixture = NativeLayoutFixture(count: 10_000)
    let frame = try #require(fixture.layout.frameForItem(at: 8000))
    let rect = CGRect(x: 0, y: frame.minY + 12, width: 1090, height: 700)
    let attributes = fixture.layout.layoutAttributesForElements(in: rect)
    #expect(attributes.count <= 12 && !attributes.isEmpty)
    #expect(attributes.allSatisfy { $0.frame.intersects(rect) })
    #expect(attributes.contains { $0.indexPath == IndexPath(item: 8000, section: 0) })
    #expect(fixture.layout.layoutAttributesForElements(in: CGRect(x: -100, y: 0, width: 10, height: 100)).isEmpty)
    #expect(fixture.layout.layoutAttributesForElements(in: .infinite).count == 10_000)
}

@Test @MainActor func nativeEmptyAndNarrowLayoutsHaveFiniteGeometry() throws {
    let empty = NativeLayoutFixture(width: 200, count: 0)
    #expect(empty.layout.collectionViewContentSize == CGSize(width: 200, height: 32))
    #expect(empty.layout.insertionIndex(at: CGPoint(x: 50, y: 8)) == 0)
    #expect(empty.layout.layoutAttributesForElements(in: .infinite).isEmpty)
    let narrow = NativeLayoutFixture(width: 200, count: 2)
    #expect(narrow.layout.frameForItem(at: 0) == CGRect(x: 24, y: 8, width: 152, height: 344))
    let capped = NativeLayoutFixture(width: 480, count: 2)
    #expect(capped.layout.frameForItem(at: 0)?.width == 330)
}

@Test func nativeEdgePolicyPermitsBoundedTopAndBottomOverflowWithoutEnteringSidebar() {
    let viewport = CGRect(x: 190, y: 100, width: 900, height: 600)
    let allowed = CGRect(x: 0, y: 20, width: 1090, height: 740)
    #expect(NativeWallpaperAutoscroll.velocity(pointer: CGPoint(x: 400, y: 99), viewport: viewport, allowedBounds: allowed) == -720)
    #expect(NativeWallpaperAutoscroll.velocity(pointer: CGPoint(x: 400, y: 20), viewport: viewport, allowedBounds: allowed) == -720)
    #expect(NativeWallpaperAutoscroll.velocity(pointer: CGPoint(x: 400, y: 701), viewport: viewport, allowedBounds: allowed) == 720)
    #expect(NativeWallpaperAutoscroll.velocity(pointer: CGPoint(x: 400, y: 760), viewport: viewport, allowedBounds: allowed) == 720)
    for point in [CGPoint(x: 189, y: 50), CGPoint(x: 1091, y: 700), CGPoint(x: 400, y: 19), CGPoint(x: 400, y: 761)] {
        #expect(NativeWallpaperAutoscroll.velocity(pointer: point, viewport: viewport, allowedBounds: allowed) == 0)
    }
    #expect(NativeWallpaperAutoscroll.velocity(pointer: CGPoint(x: 400, y: 124), viewport: viewport, allowedBounds: allowed) == -180)
    #expect(abs(NativeWallpaperAutoscroll.velocity(pointer: CGPoint(x: 400, y: 676), viewport: viewport, allowedBounds: allowed) - 568.888_888_889) < 0.000_001)
    #expect(NativeWallpaperAutoscroll.velocity(pointer: CGPoint(x: 400, y: 400), viewport: viewport, allowedBounds: allowed) == 0)
}

@Test func nativeEdgePolicyClampsElapsedTimeOffsetsAndRejectsInvalidGeometry() {
    #expect(NativeWallpaperAutoscroll.nextOffset(current: 500, velocity: 720, elapsed: 10, minimum: 0, maximum: 1000) == 572)
    #expect(NativeWallpaperAutoscroll.nextOffset(current: 980, velocity: 720, elapsed: 0.1, minimum: 0, maximum: 1000) == 1000)
    #expect(NativeWallpaperAutoscroll.nextOffset(current: 20, velocity: -720, elapsed: 0.1, minimum: 0, maximum: 1000) == 0)
    #expect(NativeWallpaperAutoscroll.nextOffset(current: 0, velocity: 720, elapsed: 0.1, minimum: 0, maximum: 0) == 0)
    let rect = CGRect(x: 0, y: 0, width: 100, height: 40)
    #expect(NativeWallpaperAutoscroll.velocity(pointer: CGPoint(x: 50, y: 20), viewport: rect, allowedBounds: rect) == 0)
    #expect(NativeWallpaperAutoscroll.velocity(pointer: CGPoint(x: CGFloat.nan, y: 0), viewport: rect, allowedBounds: rect) == 0)
    #expect(NativeWallpaperAutoscroll.velocity(pointer: .zero, viewport: .zero, allowedBounds: rect) == 0)
}

@Test func nativeBottomEdgeStartsAt120PointsAndHasA12PointFullSpeedPlateau() {
    let viewport = CGRect(x: 190, y: 100, width: 900, height: 600)
    let allowed = CGRect(x: 0, y: 20, width: 1090, height: 740)
    func speed(distance: CGFloat) -> CGFloat {
        NativeWallpaperAutoscroll.velocity(pointer: CGPoint(x: 400, y: viewport.maxY - distance),
            viewport: viewport, allowedBounds: allowed)
    }
    #expect(speed(distance: 121) == 0 && speed(distance: 120) == 0)
    #expect(speed(distance: 119) > 0 && speed(distance: 119) < 1)
    #expect(abs(speed(distance: 66) - 180) < 0.000_001)
    #expect(abs(speed(distance: 24) - 568.888_888_889) < 0.000_001)
    for distance in [CGFloat(12), 10, 5, 1, 0, -5] {
        #expect(speed(distance: distance) == 720, "Final 12 points and permitted overflow must stay at one speed")
    }
    #expect(speed(distance: 12.01) < 720 && speed(distance: 12.01) > 719.8)
    #expect(speed(distance: 11.99) == 720)
    // The expanded band must not make the sidebar or outside-window eligible.
    for point in [CGPoint(x: 189, y: 600), CGPoint(x: 1091, y: 600), CGPoint(x: 400, y: 761)] {
        #expect(NativeWallpaperAutoscroll.velocity(pointer: point, viewport: viewport, allowedBounds: allowed) == 0)
    }
}

private let nativeBottomBandCases: [(height: CGFloat, zone: CGFloat, plateau: CGFloat)] = [
    (20, 10, 1), (40, 20, 2), (100, 48, 4.8), (191, 48, 4.8),
    (192, 48, 4.8), (300, 75, 7.5), (480, 120, 12), (800, 120, 12)
]

@Test func nativeBottomBandAdaptsWithoutShrinkingTheLegacyShortViewportBand() {
    for scenario in nativeBottomBandCases {
        let viewport = CGRect(x: 190, y: 100, width: 600, height: scenario.height)
        let allowed = CGRect(x: 0, y: 0, width: 900, height: scenario.height + 200)
        func speed(distance: CGFloat) -> CGFloat {
            NativeWallpaperAutoscroll.velocity(pointer: CGPoint(x: 400, y: viewport.maxY - distance),
                viewport: viewport, allowedBounds: allowed)
        }
        #expect(speed(distance: scenario.zone) == 0, "height=\(scenario.height), band start=\(scenario.zone)")
        #expect(speed(distance: scenario.zone - 0.1) > 0)
        #expect(abs(speed(distance: scenario.plateau) - 720) < 0.000_001,
                "height=\(scenario.height), plateau=\(scenario.plateau)")
        #expect(speed(distance: scenario.plateau / 2) == 720)
        #expect(speed(distance: scenario.plateau + 0.1) < 720)
        #expect(scenario.zone <= scenario.height / 2)
    }
}

@Test func nativeTopEdgeRetainsItsExactLegacyCurveAndAllowedOverflow() {
    for scenario in nativeBottomBandCases {
        let viewport = CGRect(x: 190, y: 100, width: 600, height: scenario.height)
        let allowed = CGRect(x: 0, y: 0, width: 900, height: scenario.height + 200)
        let topZone = min(CGFloat(48), scenario.height / 2)
        for fraction in [CGFloat(0), 0.1, 0.25, 0.5, 0.75, 0.9, 1] {
            let distance = topZone * fraction
            let point = CGPoint(x: 400, y: viewport.minY + distance)
            let actualDistance = point.y - viewport.minY
            let depth = 1 - actualDistance / topZone
            let expected = actualDistance < topZone ? -720 * depth * depth : 0
            #expect(NativeWallpaperAutoscroll.velocity(pointer: point, viewport: viewport, allowedBounds: allowed) == expected)
        }
        for y in [CGFloat(0), 50, 99, 100] {
            #expect(NativeWallpaperAutoscroll.velocity(pointer: CGPoint(x: 400, y: y), viewport: viewport,
                allowedBounds: allowed) == -720)
        }
    }
}

@Test func nativeAsymmetricEdgesRemainFiniteMonotonicAndNeverOverlap() {
    for scenario in nativeBottomBandCases {
        let viewport = CGRect(x: 190, y: 100, width: 600, height: scenario.height)
        let allowed = CGRect(x: 0, y: 0, width: 900, height: scenario.height + 200)
        var previous = -CGFloat.infinity
        for sample in 0...200 {
            let point = CGPoint(x: 400, y: viewport.minY + scenario.height * CGFloat(sample) / 200)
            let speed = NativeWallpaperAutoscroll.velocity(pointer: point, viewport: viewport, allowedBounds: allowed)
            #expect(speed.isFinite && abs(speed) <= 720)
            #expect(speed >= previous)
            if point.y < viewport.midY { #expect(speed <= 0) }
            if point.y > viewport.midY { #expect(speed >= 0) }
            previous = speed
        }
        #expect(NativeWallpaperAutoscroll.velocity(pointer: CGPoint(x: 400, y: viewport.midY),
            viewport: viewport, allowedBounds: allowed) == 0)
    }
}
