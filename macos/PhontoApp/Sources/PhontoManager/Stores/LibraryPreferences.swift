import Foundation
import PhontoCore

enum LibraryFilter: Hashable {
    case all, favorites, collection(UUID)
}

/// Local presentation and reusable processing choices have no authority over
/// the system catalog, managed resources, file paths or scheduling rules.
struct LibraryPreferences: Codable, Equatable {
    struct Collection: Identifiable, Codable, Equatable {
        let id: UUID
        var name: String
        var members: Set<String> = []
    }
    struct Preset: Identifiable, Codable, Equatable {
        let id: UUID
        var name: String
        var processing: VideoProcessingOptions
    }
    static let key = "Phonto.libraryPreferences.v1"
    private(set) var favorites: Set<String> = []
    private(set) var collections: [Collection] = []
    private(set) var presets: [Preset] = []

    static func read(_ defaults: UserDefaults?) -> Self {
        guard let bytes = defaults?.data(forKey: key), bytes.count <= 2_097_152,
              let value = try? PropertyListDecoder().decode(Self.self, from: bytes),
              Set(value.collections.map(\.id)).count == value.collections.count,
              Set(value.presets.map(\.id)).count == value.presets.count,
              value.presets.allSatisfy({ [nil, 120, 240].contains($0.processing.interpolateFps) }) else { return Self() }
        return value
    }

    func save(_ defaults: UserDefaults?) {
        guard let defaults, let data = try? PropertyListEncoder().encode(self) else { return }
        if data.count <= 2_097_152 { defaults.set(data, forKey: Self.key) }
    }

    func filtered(_ items: [WallpaperItem], by filter: LibraryFilter) -> [WallpaperItem] {
        switch filter {
        case .all: return items
        case .favorites: return items.filter { favorites.contains($0.id) }
        case .collection(let id):
            guard let members = collections.first(where: { $0.id == id })?.members else { return [] }
            return items.filter { members.contains($0.id) }
        }
    }

    mutating func favorite(_ id: String) {
        if !favorites.insert(id).inserted { favorites.remove(id) }
    }

    mutating func toggle(_ item: String, in group: UUID) {
        guard let index = collections.firstIndex(where: { $0.id == group }) else { return }
        if !collections[index].members.insert(item).inserted { collections[index].members.remove(item) }
    }

    mutating func transferMembership(from old: String, to new: String) {
        if favorites.contains(old) { favorites.insert(new) }
        for index in collections.indices where collections[index].members.contains(old) {
            collections[index].members.insert(new)
        }
    }

    static func validName(_ value: String, otherNames: [String]) -> Bool {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && name.count <= 64 && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) &&
            !otherNames.contains { $0.localizedCaseInsensitiveCompare(name) == .orderedSame }
    }

    @discardableResult mutating func saveCollection(_ value: String, id: UUID? = nil, including item: String? = nil) -> Bool {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validName(name, otherNames: collections.filter { $0.id != id }.map(\.name)) else { return false }
        if let id {
            guard let index = collections.firstIndex(where: { $0.id == id }) else { return false }
            collections[index].name = name
        } else {
            collections.append(Collection(id: UUID(), name: name, members: item.map { [$0] } ?? []))
        }
        return true
    }

    mutating func removeCollection(_ id: UUID) { collections.removeAll { $0.id == id } }
    mutating func removePreset(_ id: UUID) { presets.removeAll { $0.id == id } }

    @discardableResult mutating func savePreset(_ value: String, processing: VideoProcessingOptions) -> Bool {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validName(name, otherNames: presets.map(\.name)),
              [nil, 120, 240].contains(processing.interpolateFps) else { return false }
        presets.append(Preset(id: UUID(), name: name, processing: processing))
        return true
    }
}

extension AppStore {
    var collectionName: String {
        switch libraryFilter {
        case .all: L10n.text("organize.all")
        case .favorites: L10n.text("organize.favorites")
        case .collection(let id): organization.collections.first { $0.id == id }?.name ?? L10n.text("organize.all")
        }
    }

    func openCollections(for item: WallpaperItem? = nil) {
        guard mayMutate else { return }
        collectionItem = item
        collectionsPresented = true
    }

    /// Validate every selected source before changing a single draft. Each
    /// keeps its own trim, playback speed, title, source and identity.
    @discardableResult
    func applyProcessing(_ options: VideoProcessingOptions, to ids: Set<UUID>) -> Bool {
        guard editorPresented, !isPreparing, !isAnalysisBusy, !quitPending, !ids.isEmpty else { return false }
        let selected = drafts.filter { ids.contains($0.id) }
        guard selected.count == ids.count, selected.allSatisfy({ draft in
            var candidate = draft
            candidate.processing = options
            return candidate.supportsProcessing
        }) else {
            show(BackendFailure(code: "invalid_input", message: "The output settings are not compatible with all selected videos.",
                                detailKey: "preset.incompatible"))
            return false
        }
        for var draft in selected {
            draft.processing = options
            updateDraft(draft)
        }
        if failure?.detailKey == "preset.incompatible" { dismissFailure() }
        return true
    }
}
