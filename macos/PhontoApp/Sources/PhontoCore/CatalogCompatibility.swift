import Foundation

private enum CatalogVersionPolicy {
    static func permitsActivation(local: UInt64?, system: UInt64?) -> Bool {
        guard let local, let system else { return false }
        switch (local, system) {
        case (1, 1), (2, 1), (2, 2), (3, 3): return true
        default: return false
        }
    }

    static func permitsUpgrade(from: UInt64?, to: UInt64?) -> Bool {
        guard let from, let to else { return false }
        switch (from, to) {
        case (1, 2), (2, 3): return true
        default: return false
        }
    }
}

/// Read-only format evidence. Compatible does not establish system adoption or playback.
public struct CatalogCompatibility: Decodable, Sendable, Equatable {
    public enum State: String, Sendable { case compatible, upgradeRequired = "upgrade_required", unsupported, unknown }
    public let state: State
    public let localVersion: UInt64?
    public let systemVersion: UInt64?
    public let canUpgrade: Bool
    public let detail: String?

    public static let unknown = CatalogCompatibility(state: .unknown, localVersion: nil, systemVersion: nil,
        canUpgrade: false, detail: nil)

    private init(state: State, localVersion: UInt64?, systemVersion: UInt64?, canUpgrade: Bool, detail: String?) {
        self.state = state; self.localVersion = localVersion; self.systemVersion = systemVersion
        self.canUpgrade = canUpgrade; self.detail = detail
    }

    enum CodingKeys: String, CodingKey {
        case state, localVersion = "local_version", systemVersion = "system_version", canUpgrade = "can_upgrade", detail
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        state = State(rawValue: try values.decode(String.self, forKey: .state)) ?? .unknown
        localVersion = try values.decodeIfPresent(UInt64.self, forKey: .localVersion)
        systemVersion = try values.decodeIfPresent(UInt64.self, forKey: .systemVersion)
        canUpgrade = try values.decode(Bool.self, forKey: .canUpgrade)
        detail = try values.decodeIfPresent(String.self, forKey: .detail)
        let valid: Bool = switch state {
        case .compatible:
            CatalogVersionPolicy.permitsActivation(local: localVersion, system: systemVersion) && !canUpgrade
        case .upgradeRequired:
            CatalogVersionPolicy.permitsUpgrade(from: localVersion, to: systemVersion) && canUpgrade
        case .unsupported, .unknown: !canUpgrade
        }
        guard valid, localVersion != 0, systemVersion != 0,
              detail == nil || detail?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            throw DecodingError.dataCorruptedError(forKey: .state, in: values,
                debugDescription: "The catalog compatibility evidence is inconsistent.")
        }
    }

    public var permitsActivation: Bool { state == .compatible }
    public var userMessage: String {
        switch state {
        case .compatible: L10n.text("catalog.compatible")
        case .upgradeRequired: L10n.text("catalog.upgrade_required")
        case .unsupported: L10n.text("catalog.unsupported")
        case .unknown: L10n.text("catalog.unknown")
        }
    }
    public var failure: BackendFailure {
        BackendFailure(code: "catalog_incompatible", message: detail ?? userMessage, detail: userMessage)
    }
}

public struct CatalogUpgradeReport: Decodable, Sendable, Equatable {
    public let planToken: String
    public let fromVersion: UInt64
    public let toVersion: UInt64
    public let managedCount: UInt64
    public let changesRequired: Bool
    enum CodingKeys: String, CodingKey {
        case planToken = "plan_token", fromVersion = "from_version", toVersion = "to_version"
        case managedCount = "managed_count", changesRequired = "changes_required"
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        planToken = try values.decode(String.self, forKey: .planToken)
        fromVersion = try values.decode(UInt64.self, forKey: .fromVersion)
        toVersion = try values.decode(UInt64.self, forKey: .toVersion)
        managedCount = try values.decode(UInt64.self, forKey: .managedCount)
        changesRequired = try values.decode(Bool.self, forKey: .changesRequired)
        guard !planToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              changesRequired ? CatalogVersionPolicy.permitsUpgrade(from: fromVersion, to: toVersion) :
                (fromVersion == toVersion && CatalogVersionPolicy.permitsActivation(local: fromVersion, system: toVersion)) else {
            throw DecodingError.dataCorruptedError(forKey: .changesRequired, in: values,
                debugDescription: "The catalog upgrade report is inconsistent or unsupported.")
        }
    }
}
