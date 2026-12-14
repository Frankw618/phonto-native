import AppKit
import Foundation
import Observation
import SwiftUI
import Testing
@testable import PhontoManager

@MainActor @Observable private final class ManagedThumbnailFixtureState {
    var path: String?
    var generation = UUID()
    var unrelatedCounter = 0
    var scale: CGFloat = 1
    init(path: String?) { self.path = path }
}

@MainActor private struct ManagedThumbnailFixture: View {
    @Bindable var state: ManagedThumbnailFixtureState
    let cache: LibraryThumbnailCache
    var body: some View {
        VStack(spacing: 0) {
            ManagedWallpaperThumbnail(path: state.path, generation: state.generation,
                maximumPointSize: 80, cache: cache)
                .frame(width: 80, height: 50)
            Text("\(state.unrelatedCounter)").font(.system(size: 1)).frame(height: 1)
        }
        .frame(width: 80, height: 51)
        .background(Color.white)
        .environment(\.displayScale, state.scale)
        .environment(\.colorScheme, .light)
    }
}

@MainActor private func managedThumbnailPNG(red: UInt8, green: UInt8, blue: UInt8) throws -> Data {
    let width = 400, height = 250
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32))
    let bytes = try #require(bitmap.bitmapData)
    for index in stride(from: 0, to: bitmap.bytesPerRow * height, by: 4) {
        bytes[index] = red; bytes[index + 1] = green; bytes[index + 2] = blue; bytes[index + 3] = 255
    }
    return try #require(bitmap.representation(using: .png, properties: [:]))
}

private func managedThumbnailDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("phonto-managed-thumbnail-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

@MainActor private func managedThumbnailRaster(_ host: NSView) throws -> NSBitmapImageRep {
    host.layoutSubtreeIfNeeded()
    let scale = host.window?.backingScaleFactor ?? 1
    let width = max(1, Int(ceil(host.bounds.width * scale)))
    let height = max(1, Int(ceil(host.bounds.height * scale)))
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32))
    let pixels = try #require(bitmap.bitmapData)
    pixels.initialize(repeating: 0, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
    let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    context.cgContext.scaleBy(x: scale, y: scale)
    context.cgContext.translateBy(x: -host.bounds.minX, y: -host.bounds.minY)
    host.displayIgnoringOpacity(host.bounds, in: context)
    return bitmap
}

@MainActor private func managedThumbnailColor(_ host: NSView) throws -> NSColor {
    // An explicit 8-bit context avoids cacheDisplay's HDR-adjusted colors and
    // makes comparisons against the synthetic PNG's primary colors stable.
    let bitmap = try managedThumbnailRaster(host)
    return try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
}

@MainActor private func waitForManagedThumbnail(_ host: NSView,
    matching predicate: (NSColor) -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while ContinuousClock.now < deadline {
        host.layoutSubtreeIfNeeded()
        if predicate(try managedThumbnailColor(host)) { return }
        try await Task.sleep(for: .milliseconds(15))
    }
    Issue.record("The mounted thumbnail did not display the expected synthetic image")
}

private func managedThumbnailIsRed(_ color: NSColor) -> Bool {
    color.redComponent > 0.8 && color.greenComponent < 0.2 && color.blueComponent < 0.2
}

private func managedThumbnailIsGreen(_ color: NSColor) -> Bool {
    color.greenComponent > 0.8 && color.redComponent < 0.2 && color.blueComponent < 0.2
}

@Suite(.serialized) @MainActor struct ManagedWallpaperThumbnailTests {
    @Test func mountedThumbnailReusesOneDecodeAcrossUnrelatedRendersAndTracksDisplayScale() async throws {
        LayoutTestSupport.prepareApplication()
        let directory = try managedThumbnailDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("synthetic.png")
        try managedThumbnailPNG(red: 255, green: 0, blue: 0).write(to: file)
        let cache = LibraryThumbnailCache(), state = ManagedThumbnailFixtureState(path: file.path)
        let (host, window) = LayoutTestSupport.mount(ManagedThumbnailFixture(state: state, cache: cache),
            size: CGSize(width: 80, height: 51))
        defer { LayoutTestSupport.unmount(window) }
        try await waitForManagedThumbnail(host, matching: managedThumbnailIsRed)
        let initial = await cache.statistics()
        #expect(initial.decodeCount == 1 && initial.mainThreadDecodeCount == 0)
        for index in 1...20 {
            state.unrelatedCounter = index
            host.layoutSubtreeIfNeeded()
            await Task.yield()
        }
        let repeated = await cache.statistics()
        #expect(repeated.decodeCount == initial.decodeCount)
        #expect(repeated.cacheHitCount == initial.cacheHitCount)
        #expect(managedThumbnailIsRed(try managedThumbnailColor(host)))

        state.generation = UUID()
        let refreshDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await cache.statistics().cacheHitCount == repeated.cacheHitCount, ContinuousClock.now < refreshDeadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await cache.statistics().decodeCount == 1)
        #expect(await cache.statistics().cacheHitCount == repeated.cacheHitCount + 1)
        #expect(managedThumbnailIsRed(try managedThumbnailColor(host)))

        state.scale = 2
        try await Task.sleep(for: .milliseconds(30))
        try await waitForManagedThumbnail(host, matching: managedThumbnailIsRed)
        let scaled = await cache.statistics()
        #expect(scaled.decodeCount == 2 && scaled.mainThreadDecodeCount == 0)
    }

    @Test func mountedThumbnailRefreshesChangedBytesAtTheSamePathOnlyForNewGeneration() async throws {
        LayoutTestSupport.prepareApplication()
        let directory = try managedThumbnailDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("replacement.png")
        try managedThumbnailPNG(red: 255, green: 0, blue: 0).write(to: file)
        let cache = LibraryThumbnailCache(), state = ManagedThumbnailFixtureState(path: file.path)
        let (host, window) = LayoutTestSupport.mount(ManagedThumbnailFixture(state: state, cache: cache),
            size: CGSize(width: 80, height: 51))
        defer { LayoutTestSupport.unmount(window) }
        try await waitForManagedThumbnail(host, matching: managedThumbnailIsRed)
        try managedThumbnailPNG(red: 0, green: 255, blue: 0).write(to: file)
        state.unrelatedCounter += 1
        host.layoutSubtreeIfNeeded()
        await Task.yield()
        #expect(managedThumbnailIsRed(try managedThumbnailColor(host)))
        #expect(await cache.statistics().decodeCount == 1)
        state.generation = UUID()
        try await waitForManagedThumbnail(host, matching: managedThumbnailIsGreen)
        #expect(await cache.statistics().decodeCount == 2)
        #expect(await cache.statistics().mainThreadDecodeCount == 0)
    }

    @Test func clearedThumbnailPathCannotRevealAnObsoleteImageAndCanLoadAgain() async throws {
        LayoutTestSupport.prepareApplication()
        let directory = try managedThumbnailDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let red = directory.appendingPathComponent("first.png"), green = directory.appendingPathComponent("second.png")
        try managedThumbnailPNG(red: 255, green: 0, blue: 0).write(to: red)
        try managedThumbnailPNG(red: 0, green: 255, blue: 0).write(to: green)
        let cache = LibraryThumbnailCache(), state = ManagedThumbnailFixtureState(path: red.path)
        let (host, window) = LayoutTestSupport.mount(ManagedThumbnailFixture(state: state, cache: cache),
            size: CGSize(width: 80, height: 51))
        defer { LayoutTestSupport.unmount(window) }
        try await waitForManagedThumbnail(host, matching: managedThumbnailIsRed)
        state.path = green.path
        host.layoutSubtreeIfNeeded()
        await Task.yield()
        state.path = nil
        try await waitForManagedThumbnail(host) { color in
            !managedThumbnailIsRed(color) && !managedThumbnailIsGreen(color)
        }
        // Drain any older actor work before checking that clearing remains final.
        _ = await cache.statistics()
        try await Task.sleep(for: .milliseconds(30))
        let cleared = try managedThumbnailColor(host)
        #expect(!managedThumbnailIsRed(cleared) && !managedThumbnailIsGreen(cleared))
        state.path = green.path
        try await waitForManagedThumbnail(host, matching: managedThumbnailIsGreen)
        #expect(await cache.statistics().mainThreadDecodeCount == 0)
    }
}

@Test @MainActor func memoryTrimDoesNotInvalidateAnImageCurrentlyInUse() async throws {
    let directory = try managedThumbnailDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("owned.png")
    try managedThumbnailPNG(red: 255, green: 0, blue: 0).write(to: file)
    let cache = LibraryThumbnailCache()
    let key = try #require(LibraryThumbnailCache.Key(path: file.path, generation: UUID(), maximumPixelSize: 128))
    let original = await cache.image(for: key)
    #expect(await cache.statistics().residentBytes > 0)
    await cache.trimForMemoryPressure()
    let trimmed = await cache.statistics()
    #expect(trimmed.residentBytes == 0 && trimmed.entryCount == 0)
    let reloaded = await cache.image(for: key)
    #expect(original?.width == reloaded?.width && reloaded != nil)
    #expect(await cache.statistics().decodeCount == 2)
}
