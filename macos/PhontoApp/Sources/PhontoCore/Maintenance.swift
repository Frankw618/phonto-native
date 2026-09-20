import Foundation

public struct CleanupOutcome: Decodable, Sendable, Equatable {
    public let pending: Bool
    public let detail: String?
}

public struct MaintenanceReport: Decodable, Sendable, Equatable {
    public let managedCount: UInt64
    public let managedBytes: UInt64
    public let backupBytes: UInt64
    public let legacyBytes: UInt64
    /// Managed media the catalog no longer lists but Phonto can prove it made; absent from older helpers.
    public let orphanBytes: UInt64
    public let reclaimableBytes: UInt64
    public let retainedBytes: UInt64
    public let items: [MaintenanceItem]
    public let blockers: [String]
    public let cleanupPending: Bool
    public let planToken: String
    enum CodingKeys: String, CodingKey {
        case items, blockers
        case managedCount = "managed_count", managedBytes = "managed_bytes", backupBytes = "backup_bytes"
        case legacyBytes = "legacy_bytes", orphanBytes = "orphan_bytes", reclaimableBytes = "reclaimable_bytes", retainedBytes = "retained_bytes"
        case cleanupPending = "cleanup_pending"
        case planToken = "plan_token"
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        managedCount = try values.decode(UInt64.self, forKey: .managedCount)
        managedBytes = try values.decode(UInt64.self, forKey: .managedBytes)
        backupBytes = try values.decode(UInt64.self, forKey: .backupBytes)
        legacyBytes = try values.decode(UInt64.self, forKey: .legacyBytes)
        orphanBytes = try values.decodeIfPresent(UInt64.self, forKey: .orphanBytes) ?? 0
        reclaimableBytes = try values.decode(UInt64.self, forKey: .reclaimableBytes)
        retainedBytes = try values.decode(UInt64.self, forKey: .retainedBytes)
        items = try values.decode([MaintenanceItem].self, forKey: .items)
        blockers = try values.decode([String].self, forKey: .blockers)
        cleanupPending = try values.decode(Bool.self, forKey: .cleanupPending)
        planToken = try values.decode(String.self, forKey: .planToken)
    }
}

public struct MaintenanceItem: Decodable, Sendable, Equatable {
    public let id: String
    public let kind: String
    public let bytes: UInt64
    public let disposition: String
    public let reason: String?
}
