import CoreGraphics
import SwiftUI

/// SwiftUI consumers share the native library's decoded-image cache. The body
/// only selects a prepared image; file access belongs to the cache actor.
struct ManagedWallpaperThumbnail: View {
    let path: String?
    let generation: UUID
    let maximumPointSize: CGFloat
    private let cache: LibraryThumbnailCache
    @Environment(\.displayScale) private var displayScale
    @State private var loaded: LoadedImage?

    private struct LoadedImage {
        let key: LibraryThumbnailCache.Key
        let image: CGImage?
    }

    init(path: String?, generation: UUID = LibraryThumbnailCache.defaultGeneration,
         maximumPointSize: CGFloat, cache: LibraryThumbnailCache = .shared) {
        self.path = path
        self.generation = generation
        self.maximumPointSize = maximumPointSize
        self.cache = cache
    }

    private var key: LibraryThumbnailCache.Key? {
        guard let path, maximumPointSize.isFinite, maximumPointSize > 0,
              displayScale.isFinite, displayScale > 0 else { return nil }
        let pixels = min(1_024, maximumPointSize * displayScale)
        guard pixels.isFinite else { return nil }
        return LibraryThumbnailCache.Key(path: path, generation: generation,
            maximumPixelSize: max(1, Int(pixels.rounded(.up))))
    }

    var body: some View {
        let requestedKey = key
        Group {
            if let loaded, loaded.key.path == requestedKey?.path, let image = loaded.image {
                Image(decorative: image, scale: displayScale).resizable().scaledToFill()
            } else {
                Rectangle().fill(.quaternary)
                    .overlay { Image(systemName: "photo").foregroundStyle(.secondary) }
            }
        }
        .clipped()
        .accessibilityHidden(true)
        .task(id: requestedKey) {
            if loaded?.key.path != requestedKey?.path { loaded = nil }
            guard let requestedKey else { return }
            let image = await cache.image(for: requestedKey)
            guard !Task.isCancelled else { return }
            // A replaced or cleared path also fails the body's key check before
            // SwiftUI has a chance to deliver cancellation to this task.
            loaded = LoadedImage(key: requestedKey, image: image)
        }
    }
}
