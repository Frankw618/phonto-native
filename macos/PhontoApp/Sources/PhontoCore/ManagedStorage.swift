import Foundation

/// Logical lengths of the managed video and thumbnail, read by the helper.
/// These values exclude source media and existing recovery backups. They do
/// not represent allocated disk blocks or a guarantee of filesystem free space.
public struct ManagedStorage: Codable, Sendable, Equatable {
    public let videoBytes: UInt64
    public let thumbnailBytes: UInt64
    /// Conservative immediate recovery estimate for the current delete flow.
    public let reclaimableBytes: UInt64

    enum CodingKeys: String, CodingKey {
        case videoBytes = "video_bytes"
        case thumbnailBytes = "thumbnail_bytes"
        case reclaimableBytes = "reclaimable_bytes"
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        videoBytes = try values.decode(UInt64.self, forKey: .videoBytes)
        thumbnailBytes = try values.decode(UInt64.self, forKey: .thumbnailBytes)
        reclaimableBytes = try values.decode(UInt64.self, forKey: .reclaimableBytes)
        guard !videoBytes.addingReportingOverflow(thumbnailBytes).overflow else {
            throw DecodingError.dataCorruptedError(forKey: .thumbnailBytes, in: values,
                debugDescription: "Managed resource sizes exceed the supported byte count.")
        }
    }

    /// Decoding rejects overflow before an instance becomes available.
    public var totalBytes: UInt64 { videoBytes + thumbnailBytes }

    public var formattedSize: String { Self.format(totalBytes) }
    public var formattedVideoSize: String { Self.format(videoBytes) }
    public var formattedThumbnailSize: String { Self.format(thumbnailBytes) }
    public var formattedReclaimableSize: String { Self.format(reclaimableBytes) }

    public static func format(_ bytes: UInt64) -> String {
        guard let signedBytes = Int64(exactly: bytes) else {
            // ByteCountFormatter accepts only Int64. Keep larger protocol
            // values exact without a trapping conversion or silent clamp.
            return L10n.format("storage.exact_bytes", bytes.formatted(.number.locale(AppLanguage.current.locale)))
        }
        return signedBytes.formatted(.byteCount(style: .file, spellsOutZero: false).locale(AppLanguage.current.locale))
    }
}

public extension WallpaperItem {
    /// Logical content totals; APFS may share physical blocks between copies.
    /// A helper that reports protection but cannot measure its recovery copy
    /// cannot establish a combined total. Older helpers report playback only.
    var totalManagedBytes: UInt64? {
        guard protectionState == nil || durableBytes != nil else { return nil }
        return storage.map { $0.totalBytes + (durableBytes ?? 0) }
    }
    var totalReclaimableBytes: UInt64? {
        guard protectionState == nil || durableBytes != nil else { return nil }
        return storage.map { $0.reclaimableBytes + (durableBytes ?? 0) }
    }
    var formattedManagedSize: String? { totalManagedBytes.map(ManagedStorage.format) }
}
