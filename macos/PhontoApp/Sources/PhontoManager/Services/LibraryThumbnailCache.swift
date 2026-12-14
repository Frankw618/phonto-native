import CoreGraphics
import Darwin
import Foundation
import ImageIO

/// A serial image worker and bounded decoded-image cache. The actor never
/// suspends between lookup, decode, and insertion, so simultaneous requests for
/// one key share the first decoded result without spawning per-image workers.
actor LibraryThumbnailCache {
    static let shared = LibraryThumbnailCache()
    static let defaultGeneration = UUID()

    struct Key: Hashable, Sendable {
        let path: String
        let generation: UUID
        let pixelBucket: Int

        init?(path: String, generation: UUID, maximumPixelSize: Int) {
            guard path.hasPrefix("/"), !path.isEmpty, maximumPixelSize > 0 else { return nil }
            self.path = path
            self.generation = generation
            let requested = min(maximumPixelSize, 1_024)
            pixelBucket = [128, 256, 384, 512, 768, 1_024].first { $0 >= requested } ?? 1_024
        }
    }

    struct Statistics: Equatable, Sendable {
        let decodeCount: Int
        let cacheHitCount: Int
        let entryCount: Int
        let residentBytes: Int
        let mainThreadDecodeCount: Int
    }

    private struct Entry {
        let image: CGImage?
        let cost: Int
        var lastAccess: UInt64
    }

    /// A refresh generation requests inspection, not another decode. Nanosecond
    /// ctime also detects in-place replacement when size/mtime were preserved.
    private struct ResourceIdentity: Hashable {
        let device: dev_t
        let inode: ino_t
        let mode: mode_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        static func read(_ path: String) -> Self? {
            var value = stat()
            guard lstat(path, &value) == 0, value.st_mode & S_IFMT == S_IFREG else { return nil }
            return Self(device: value.st_dev, inode: value.st_ino, mode: value.st_mode, size: value.st_size,
                modifiedSeconds: value.st_mtimespec.tv_sec, modifiedNanoseconds: value.st_mtimespec.tv_nsec,
                changedSeconds: value.st_ctimespec.tv_sec, changedNanoseconds: value.st_ctimespec.tv_nsec)
        }
    }

    private enum CacheKey: Hashable {
        case resource(path: String, identity: ResourceIdentity, pixelBucket: Int)
        // Failed loads retry on the next explicit refresh, including when a
        // transient read error left the file's metadata unchanged.
        case failed(Key)
    }

    private let maximumBytes: Int
    private let maximumEntries: Int
    private let decoder: @Sendable (Key) -> CGImage?
    private var entries: [CacheKey: Entry] = [:]
    private var residentBytes = 0
    private var accessClock: UInt64 = 0
    private var decodeCount = 0
    private var cacheHitCount = 0
    private var mainThreadDecodeCount = 0

    init(maximumBytes: Int = 64 * 1_024 * 1_024, maximumEntries: Int = 128,
         decoder: (@Sendable (Key) -> CGImage?)? = nil) {
        self.maximumBytes = max(0, maximumBytes)
        self.maximumEntries = max(0, maximumEntries)
        self.decoder = decoder ?? Self.decode
    }

    func image(for key: Key) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        accessClock &+= 1
        if let entry = cached(.failed(key)) { return entry.image }
        // One bounded retry handles replacement while ImageIO was reading.
        // Never publish or cache the old pixels under the replacement's identity.
        for _ in 0..<2 {
            guard !Task.isCancelled else { return nil }
            guard let before = ResourceIdentity.read(key.path) else {
                recordDecodeAttempt()
                insert(nil, for: .failed(key))
                return nil
            }
            let resource = CacheKey.resource(path: key.path, identity: before, pixelBucket: key.pixelBucket)
            if let entry = cached(resource) { return entry.image }
            recordDecodeAttempt()
            let image = autoreleasepool { decoder(key) }
            guard ResourceIdentity.read(key.path) == before else { continue }
            guard !Task.isCancelled else { return nil }
            insert(image, for: image == nil ? .failed(key) : resource)
            return image
        }
        return nil
    }

    private func recordDecodeAttempt() {
        decodeCount += 1
        if Thread.isMainThread { mainThreadDecodeCount += 1 }
    }

    private func cached(_ key: CacheKey) -> Entry? {
        guard var entry = entries[key] else { return nil }
        cacheHitCount += 1
        entry.lastAccess = accessClock
        entries[key] = entry
        return entry
    }

    private func insert(_ image: CGImage?, for key: CacheKey) {
        let cost = image.map { $0.bytesPerRow * $0.height } ?? 0
        if maximumEntries > 0, cost <= maximumBytes {
            if let previous = entries[key] { residentBytes -= previous.cost }
            entries[key] = Entry(image: image, cost: cost, lastAccess: accessClock)
            residentBytes += cost
            evictToLimits()
        }
    }

    /// Visible views retain their own image. Discard only reusable entries.
    func trimForMemoryPressure() {
        entries.removeAll(keepingCapacity: false)
        residentBytes = 0
    }

    func statistics() -> Statistics {
        Statistics(decodeCount: decodeCount, cacheHitCount: cacheHitCount,
            entryCount: entries.count, residentBytes: residentBytes,
            mainThreadDecodeCount: mainThreadDecodeCount)
    }

    private static func decode(_ key: Key) -> CGImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: key.path) as CFURL, sourceOptions) else {
            return nil
        }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: key.pixelBucket,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary),
              image.width <= key.pixelBucket, image.height <= key.pixelBucket else { return nil }
        return image
    }

    private func evictToLimits() {
        while entries.count > maximumEntries || residentBytes > maximumBytes {
            guard let oldest = entries.min(by: { $0.value.lastAccess < $1.value.lastAccess }) else { return }
            residentBytes -= oldest.value.cost
            entries[oldest.key] = nil
        }
    }
}
