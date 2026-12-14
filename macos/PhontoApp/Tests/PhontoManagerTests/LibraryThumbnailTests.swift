import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import PhontoManager

@MainActor private func thumbnailFixture(width: Int, height: Int, color: NSColor) throws -> Data {
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32))
    let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    color.setFill()
    NSBezierPath(rect: NSRect(x: 0, y: 0, width: width, height: height)).fill()
    NSGraphicsContext.restoreGraphicsState()
    return try #require(bitmap.representation(using: .png, properties: [:]))
}

private func thumbnailFixtureDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("phonto-thumbnail-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func thumbnailKey(_ url: URL, generation: UUID, maximum: Int = 256) throws -> LibraryThumbnailCache.Key {
    try #require(LibraryThumbnailCache.Key(path: url.path, generation: generation, maximumPixelSize: maximum))
}

@Test @MainActor func concurrentThumbnailRequestsDecodeOnceAndRunOffMainThread() async throws {
    let directory = try thumbnailFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("synthetic.png")
    try thumbnailFixture(width: 800, height: 450, color: .systemBlue).write(to: file)
    let cache = LibraryThumbnailCache()
    let key = try thumbnailKey(file, generation: UUID())
    let dimensions = await withTaskGroup(of: CGSize?.self, returning: [CGSize?].self) { group in
        for _ in 0..<24 {
            group.addTask {
                await cache.image(for: key).map { CGSize(width: $0.width, height: $0.height) }
            }
        }
        var result: [CGSize?] = []
        for await size in group { result.append(size) }
        return result
    }
    #expect(dimensions.count == 24 && dimensions.allSatisfy { $0 != nil })
    #expect(dimensions.compactMap { $0 }.allSatisfy { $0.width <= 256 && $0.height <= 256 })
    let statistics = await cache.statistics()
    #expect(statistics.decodeCount == 1)
    #expect(statistics.cacheHitCount == 23)
    #expect(statistics.mainThreadDecodeCount == 0)
    #expect(statistics.entryCount == 1 && statistics.residentBytes > 0)
}

@Test @MainActor func thumbnailRefreshGenerationReloadsAChangedFileAtTheSamePath() async throws {
    let directory = try thumbnailFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("replacement.png")
    try thumbnailFixture(width: 600, height: 300, color: .systemRed).write(to: file)
    let cache = LibraryThumbnailCache()
    let initial = try thumbnailKey(file, generation: UUID())
    let first = try #require(await cache.image(for: initial))
    try thumbnailFixture(width: 300, height: 600, color: .systemGreen).write(to: file)
    let replaced = try #require(await cache.image(for: initial))
    #expect(replaced.height > replaced.width)
    let refreshed = try thumbnailKey(file, generation: UUID())
    let next = try #require(await cache.image(for: refreshed))
    #expect(first.width > first.height && next.height > next.width)
    #expect(await cache.statistics().decodeCount == 2)
}

@Test @MainActor func thumbnailRefreshesReuseUnchangedFileIdentityAcrossGenerations() async throws {
    let directory = try thumbnailFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("unchanged.png")
    try thumbnailFixture(width: 600, height: 300, color: .systemBlue).write(to: file)
    let cache = LibraryThumbnailCache()
    let initial = try thumbnailKey(file, generation: UUID())
    let first = try #require(await cache.image(for: initial))
    for _ in 0..<20 {
        let key = try thumbnailKey(file, generation: UUID())
        let image = try #require(await cache.image(for: key))
        #expect(image === first)
    }
    let statistics = await cache.statistics()
    #expect(statistics.decodeCount == 1 && statistics.cacheHitCount == 20 && statistics.entryCount == 1)
    #expect(statistics.mainThreadDecodeCount == 0)
}

@Test @MainActor func thumbnailReplacementCannotReuseIdentityFromMatchingSizeAndModificationDate() async throws {
    let directory = try thumbnailFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("replaced.png")
    let bytes = try thumbnailFixture(width: 200, height: 100, color: .systemBlue)
    try bytes.write(to: file)
    let oldDate = try #require(FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
    let cache = LibraryThumbnailCache()
    let key = try thumbnailKey(file, generation: UUID())
    let first = try #require(await cache.image(for: key))
    // Preserve the old inode and create a distinct replacement with identical
    // bytes, size and mtime. A path/size/date-only cache would miss this change.
    try FileManager.default.moveItem(at: file, to: directory.appendingPathComponent("old.png"))
    try bytes.write(to: file)
    try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: file.path)
    let next = try #require(await cache.image(for: key))
    #expect(next !== first && next.width == first.width)
    #expect(await cache.statistics().decodeCount == 2)
}

private final class ThumbnailDecodeSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int {
        lock.lock(); defer { lock.unlock() }
        count += 1
        return count
    }
}

@Test @MainActor func thumbnailChangedDuringDecodeDiscardsOldPixelsBeforeCaching() async throws {
    let directory = try thumbnailFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("changing.png")
    let old = try thumbnailFixture(width: 200, height: 100, color: .systemRed)
    let replacement = try thumbnailFixture(width: 100, height: 200, color: .systemGreen)
    try old.write(to: file)
    let sequence = ThumbnailDecodeSequence()
    let cache = LibraryThumbnailCache(decoder: { _ in
        let first = sequence.next() == 1
        if first { try? replacement.write(to: file, options: .atomic) }
        guard let source = CGImageSourceCreateWithData((first ? old : replacement) as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    })
    let initial = try thumbnailKey(file, generation: UUID())
    let image = try #require(await cache.image(for: initial))
    #expect(image.height > image.width)
    let refreshed = try thumbnailKey(file, generation: UUID())
    let next = try #require(await cache.image(for: refreshed))
    #expect(next === image)
    #expect(await cache.statistics().decodeCount == 2)
}

@Test @MainActor func thumbnailPixelBucketsBoundLargeImagesAndShareEquivalentSizes() async throws {
    let directory = try thumbnailFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("wide.png")
    try thumbnailFixture(width: 1_800, height: 900, color: .systemPurple).write(to: file)
    let cache = LibraryThumbnailCache()
    let generation = UUID()
    let small = try thumbnailKey(file, generation: generation, maximum: 190)
    let sameBucket = try thumbnailKey(file, generation: generation, maximum: 220)
    #expect(small == sameBucket)
    let first = try #require(await cache.image(for: small))
    _ = await cache.image(for: sameBucket)
    #expect(max(first.width, first.height) <= small.pixelBucket)
    let large = try thumbnailKey(file, generation: generation, maximum: Int.max)
    let second = try #require(await cache.image(for: large))
    #expect(large.pixelBucket == 1_024 && max(second.width, second.height) <= 1_024)
    #expect(second.width > first.width)
    #expect(await cache.statistics().decodeCount == 2)
    #expect(LibraryThumbnailCache.Key(path: "relative.png", generation: generation, maximumPixelSize: 128) == nil)
    #expect(LibraryThumbnailCache.Key(path: file.path, generation: generation, maximumPixelSize: 0) == nil)
}

@Test @MainActor func thumbnailCacheEvictsLeastRecentlyUsedEntriesAtCountLimit() async throws {
    let directory = try thumbnailFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let data = try thumbnailFixture(width: 128, height: 128, color: .systemOrange)
    let urls = (0..<3).map { directory.appendingPathComponent("image-\($0).png") }
    for url in urls { try data.write(to: url) }
    let generation = UUID()
    let keys = try urls.map { try thumbnailKey($0, generation: generation, maximum: 128) }
    let cache = LibraryThumbnailCache(maximumBytes: 1_024 * 1_024, maximumEntries: 2)
    _ = await cache.image(for: keys[0])
    _ = await cache.image(for: keys[1])
    _ = await cache.image(for: keys[0]) // The first image is now most recent.
    _ = await cache.image(for: keys[2])
    #expect(await cache.statistics().entryCount == 2)
    _ = await cache.image(for: keys[0])
    #expect(await cache.statistics().decodeCount == 3)
    _ = await cache.image(for: keys[1])
    #expect(await cache.statistics().decodeCount == 4)
}

@Test @MainActor func thumbnailCacheEnforcesDecodedByteBudget() async throws {
    let directory = try thumbnailFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let data = try thumbnailFixture(width: 128, height: 128, color: .systemYellow)
    let firstURL = directory.appendingPathComponent("first.png")
    let secondURL = directory.appendingPathComponent("second.png")
    try data.write(to: firstURL)
    try data.write(to: secondURL)
    let generation = UUID()
    let firstKey = try thumbnailKey(firstURL, generation: generation, maximum: 128)
    let secondKey = try thumbnailKey(secondURL, generation: generation, maximum: 128)
    let reference = LibraryThumbnailCache()
    let image = try #require(await reference.image(for: firstKey))
    let cost = image.bytesPerRow * image.height
    let cache = LibraryThumbnailCache(maximumBytes: cost, maximumEntries: 128)
    _ = await cache.image(for: firstKey)
    _ = await cache.image(for: secondKey)
    let statistics = await cache.statistics()
    #expect(statistics.entryCount == 1 && statistics.residentBytes <= cost)
    _ = await cache.image(for: firstKey)
    #expect(await cache.statistics().decodeCount == 3)
}

@Test(arguments: [false, true])
@MainActor func failedThumbnailLoadsAreRetriedOnlyAfterGenerationChanges(repaired: Bool) async throws {
    let directory = try thumbnailFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let missing = directory.appendingPathComponent("missing.png")
    let cache = LibraryThumbnailCache()
    let initial = try thumbnailKey(missing, generation: UUID())
    #expect(await cache.image(for: initial) == nil)
    if repaired { try thumbnailFixture(width: 200, height: 100, color: .systemGreen).write(to: missing) }
    #expect(await cache.image(for: initial) == nil)
    #expect(await cache.statistics().decodeCount == 1)
    let refreshed = try thumbnailKey(missing, generation: UUID())
    #expect((await cache.image(for: refreshed) != nil) == repaired)
    #expect(await cache.statistics().decodeCount == 2)
}

@Test func cancelledThumbnailRequestDoesNotStartDecoding() async throws {
    let directory = try thumbnailFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let cache = LibraryThumbnailCache()
    let key = try thumbnailKey(directory.appendingPathComponent("not-needed.png"), generation: UUID())
    let image = await Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return await cache.image(for: key)
    }.value
    #expect(image == nil)
    #expect(await cache.statistics().decodeCount == 0)
}
