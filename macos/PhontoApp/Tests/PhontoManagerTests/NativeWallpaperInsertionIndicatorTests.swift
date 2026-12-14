import AppKit
import PhontoCore
import Testing
@testable import PhontoManager

@MainActor private final class InsertionIndicatorFixture {
    let controller = NativeWallpaperLibraryController()
    let window: NSWindow
    let count = 5

    init(width: CGFloat, mode: LibraryLayoutMode) throws {
        LayoutTestSupport.prepareApplication()
        window = NSWindow(contentRect: CGRect(x: 120, y: 100, width: width, height: 500),
                          styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(CGSize(width: width, height: 500))
        let items = try (0..<count).map { index in
            try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: [
                "id": "indicator-\(index)", "name": "Synthetic \(index)", "resource_state": "ready",
                "selection": "not_selected", "can_delete": true, "can_rename": true
            ]))
        }
        controller.apply(NativeWallpaperLibraryState(items: items, mode: mode))
        settle()
    }

    func settle() {
        controller.view.layoutSubtreeIfNeeded()
        controller.viewDidLayout()
        controller.collectionView.layoutSubtreeIfNeeded()
        controller.libraryLayout.prepare()
    }

    func setMode(_ mode: LibraryLayoutMode) {
        var state = controller.state
        state.mode = mode
        controller.apply(state)
        settle()
    }

    func attributes(before index: Int) throws -> NSCollectionViewLayoutAttributes {
        let attributes = try #require(controller.libraryLayout.layoutAttributesForInterItemGap(
            before: IndexPath(item: index, section: 0)))
        #expect(attributes.representedElementCategory == .interItemGap)
        #expect(attributes.representedElementKind == NSCollectionView.elementKindInterItemGapIndicator)
        return attributes
    }

    func indicator(before index: Int) throws -> NativeWallpaperInsertionIndicator {
        // Use the production data-source factory and its registered class.
        // Constructing the custom view directly would miss a broken registration.
        let view = controller.collectionView(controller.collectionView,
            viewForSupplementaryElementOfKind: NSCollectionView.elementKindInterItemGapIndicator,
            at: IndexPath(item: index, section: 0))
        #expect(view.identifier == NSUserInterfaceItemIdentifier("wallpaper-insertion-gap"))
        return try #require(view as? NativeWallpaperInsertionIndicator)
    }

    func mount(_ indicator: NativeWallpaperInsertionIndicator, attributes: NSCollectionViewLayoutAttributes,
               appearance: NSAppearance.Name) throws {
        indicator.appearance = NSAppearance(named: appearance)
        if indicator.superview !== controller.collectionView { controller.collectionView.addSubview(indicator) }
        // AppKit applies this frame from the real inter-item-gap attributes.
        indicator.frame = attributes.frame
        indicator.layoutSubtreeIfNeeded()
        #expect(indicator.frame == attributes.frame)
    }

    func close() {
        controller.tearDown()
        window.contentViewController = nil
        window.close()
    }
}

/// Draw the actual registered NSView into a transparent external context.
/// displayIgnoringOpacity starts with this view rather than an opaque ancestor;
/// its external-context path does not clip offscreen first/end insertion gaps.
@MainActor private func rasterizeInsertionIndicator(_ view: NSView, scale: CGFloat, name: String) throws -> NSBitmapImageRep {
    let padding = 8
    let width = Int(ceil(view.bounds.width * scale)) + padding * 2
    let height = Int(ceil(view.bounds.height * scale)) + padding * 2
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32))
    let pixels = try #require(bitmap.bitmapData)
    pixels.initialize(repeating: 0, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
    let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    context.cgContext.translateBy(x: CGFloat(padding), y: CGFloat(padding))
    context.cgContext.scaleBy(x: scale, y: scale)
    view.displayIgnoringOpacity(view.bounds, in: context)
    if let directory = ProcessInfo.processInfo.environment["PHONTO_LAYOUT_OUTPUT_DIRECTORY"] {
        let root = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try #require(bitmap.representation(using: .png, properties: [:]))
            .write(to: root.appendingPathComponent("insertion-\(name)-\(Int(scale))x.png"))
    }
    return bitmap
}

@MainActor private func expectInsertionInkCoversBounds(_ view: NSView, scale: CGFloat, name: String) throws {
    let bitmap = try rasterizeInsertionIndicator(view, scale: scale, name: name)
    var minX = bitmap.pixelsWide, maxX = -1, minY = bitmap.pixelsHigh, maxY = -1, covered = 0
    var opaqueColor: NSColor?
    var largestColorDifference: CGFloat = 0
    for y in 0..<bitmap.pixelsHigh {
        for x in 0..<bitmap.pixelsWide {
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.5 else { continue }
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            covered += 1
            if color.alphaComponent > 0.99 {
                if let reference = opaqueColor {
                    largestColorDifference = max(largestColorDifference,
                        abs(color.redComponent - reference.redComponent),
                        abs(color.greenComponent - reference.greenComponent),
                        abs(color.blueComponent - reference.blueComponent))
                } else { opaqueColor = color }
            }
        }
    }
    let expectedWidth = Int(ceil(view.bounds.width * scale)), expectedHeight = Int(ceil(view.bounds.height * scale))
    #expect(maxX - minX + 1 >= max(1, expectedWidth - 2), "\(name): visible ink must span the supplied gap width")
    #expect(maxY - minY + 1 >= max(1, expectedHeight - 2), "\(name): visible ink must span the supplied gap height")
    #expect(maxX - minX + 1 <= expectedWidth + 2 && maxY - minY + 1 <= expectedHeight + 2)
    #expect(covered > Int(Double(expectedWidth * expectedHeight) * 0.8), "\(name): a dot/short dash cannot satisfy filled-gap coverage")
    #expect(opaqueColor != nil && largestColorDifference < 0.025, "Accent ink should be uniform without pinning a system RGB value")
    #expect(bitmap.colorAt(x: 0, y: 0)?.alphaComponent == 0)
    #expect(bitmap.colorAt(x: bitmap.pixelsWide - 1, y: bitmap.pixelsHigh - 1)?.alphaComponent == 0)
}

@Test @MainActor func registeredInsertionIndicatorRendersActualListAndGridGapsAcrossSizesAndAppearances() throws {
    for width in [CGFloat(670), 1090] {
        for mode in [LibraryLayoutMode.list, .grid] {
            let fixture = try InsertionIndicatorFixture(width: width, mode: mode)
            defer { fixture.close() }
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                for index in [0, 1, fixture.count] {
                    let attributes = try fixture.attributes(before: index)
                    let indicator = try fixture.indicator(before: index)
                    defer { indicator.removeFromSuperview() }
                    try fixture.mount(indicator, attributes: attributes, appearance: appearance)
                    if mode == .list {
                        #expect(attributes.frame.height == 3 && attributes.frame.width > 500)
                    } else {
                        #expect(attributes.frame.width == 3 && attributes.frame.height == NativeWallpaperItem.gridHeight)
                    }
                    for scale in [CGFloat(1), 2] {
                        try expectInsertionInkCoversBounds(indicator, scale: scale,
                            name: "\(mode.rawValue)-\(Int(width))-\(index)-\(appearance.rawValue)")
                    }
                }
            }
        }
    }
}

@Test @MainActor func sameRegisteredInsertionViewRedrawsAfterHorizontalVerticalReuseAndAppearanceChanges() throws {
    let fixture = try InsertionIndicatorFixture(width: 1090, mode: .list)
    defer { fixture.close() }
    let indicator = try fixture.indicator(before: 1)
    defer { indicator.removeFromSuperview() }
    let identity = ObjectIdentifier(indicator)
    for (mode, appearance) in [(LibraryLayoutMode.list, NSAppearance.Name.aqua),
                               (.grid, .darkAqua), (.list, .darkAqua), (.grid, .aqua)] {
        indicator.removeFromSuperview()
        fixture.setMode(mode)
        try fixture.mount(indicator, attributes: fixture.attributes(before: 1), appearance: appearance)
        #expect(ObjectIdentifier(indicator) == identity)
        try expectInsertionInkCoversBounds(indicator, scale: 2, name: "reuse-\(mode.rawValue)-\(appearance.rawValue)")
    }
    #expect(indicator.hitTest(CGPoint(x: indicator.bounds.midX, y: indicator.bounds.midY)) == nil)
    #expect(!indicator.acceptsFirstResponder && !indicator.isAccessibilityElement())
}
