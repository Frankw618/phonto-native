import Foundation

/// A reviewed, token-bound operation on Phonto's recovery and playback copies.
/// Counts describe the plan; unavailable items are preserved, while blockers
/// prevent the entire confirmation from starting.
public struct ResourceMaintenanceReport: Decodable, Sendable, Equatable {
    public struct Item: Decodable, Sendable, Equatable, Identifiable {
        public enum Action: String, Decodable, Sendable { case protect, repair, none, unavailable, blocked }
        public let id: String
        public let name: String
        public let action: Action
        public let bytes: UInt64
        public let reason: String?
    }

    public let planToken: String
    public let protectCount: Int
    public let repairCount: Int
    public let unavailableCount: Int
    public let blockedCount: Int
    /// Expected logical size of all recovery copies in this operation's scope.
    public let durableBytes: UInt64
    public let completedCount: Int
    public let failure: String?
    public let items: [Item]

    enum CodingKeys: String, CodingKey {
        case planToken = "plan_token", protectCount = "protect_count", repairCount = "repair_count"
        case unavailableCount = "unavailable_count", blockedCount = "blocked_count"
        case durableBytes = "durable_bytes", completedCount = "completed_count", failure, items
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        planToken = try values.decode(String.self, forKey: .planToken)
        protectCount = try values.decode(Int.self, forKey: .protectCount)
        repairCount = try values.decode(Int.self, forKey: .repairCount)
        unavailableCount = try values.decode(Int.self, forKey: .unavailableCount)
        blockedCount = try values.decode(Int.self, forKey: .blockedCount)
        durableBytes = try values.decode(UInt64.self, forKey: .durableBytes)
        completedCount = try values.decode(Int.self, forKey: .completedCount)
        failure = try values.decodeIfPresent(String.self, forKey: .failure)
        items = try values.decode([Item].self, forKey: .items)
        var byteCount: UInt64 = 0
        let validBytes = items.allSatisfy { item in
            let sum = byteCount.addingReportingOverflow(item.bytes)
            byteCount = sum.partialValue
            return !sum.overflow && ([.protect, .repair].contains(item.action) || item.bytes == 0)
        }
        guard !planToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              items.allSatisfy({ !$0.id.isEmpty }), Set(items.map(\.id)).count == items.count,
              protectCount == items.filter({ $0.action == .protect }).count,
              repairCount == items.filter({ $0.action == .repair }).count,
              unavailableCount == items.filter({ $0.action == .unavailable }).count,
              blockedCount == items.filter({ $0.action == .blocked }).count,
              completedCount >= 0, completedCount <= items.filter({ [.protect, .repair].contains($0.action) }).count,
              failure == nil || failure?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
              validBytes else {
            throw DecodingError.dataCorruptedError(forKey: .items, in: values,
                debugDescription: "The resource maintenance report has inconsistent counts, identities or byte sizes.")
        }
    }

    public var hasChanges: Bool { protectCount > 0 || repairCount > 0 }
    public var canConfirm: Bool { hasChanges && blockedCount == 0 }
    /// Logical bytes written by the plan, not a filesystem allocation estimate.
    public var writeBytes: UInt64 { items.reduce(0) { $0 + $1.bytes } }
}
