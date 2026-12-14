import AppKit
import Foundation

/// Native pasteboard data identifies one item and one drag attempt. Decoding
/// alone grants no authority: the collection controller and AppStore must still
/// match the local source, active session token, and current library membership.
struct ReorderDragPayload: Codable, Equatable, Identifiable, Sendable {
    static let pasteboardType = NSPasteboard.PasteboardType("local.frank.phonto.library-reorder")
    static let maximumEncodedBytes = 1_024
    static let maximumIDBytes = 128

    let id: String
    let token: UUID

    func encodedData() -> Data? {
        guard validID, let data = try? JSONEncoder().encode(self), data.count <= Self.maximumEncodedBytes else { return nil }
        return data
    }

    static func decode(_ data: Data) -> Self? {
        guard !data.isEmpty, data.count <= maximumEncodedBytes,
              let payload = try? JSONDecoder().decode(Self.self, from: data), payload.validID else { return nil }
        return payload
    }

    @MainActor func pasteboardWriter() -> NSPasteboardItem? {
        guard let data = encodedData() else { return nil }
        let item = NSPasteboardItem()
        guard item.setData(data, forType: Self.pasteboardType) else { return nil }
        return item
    }

    @MainActor static func readFrom(pasteboard: NSPasteboard) -> Self? {
        guard let items = pasteboard.pasteboardItems, items.count == 1,
              let data = items[0].data(forType: pasteboardType) else { return nil }
        return decode(data)
    }

    private var validID: Bool { !id.isEmpty && id.utf8.count <= Self.maximumIDBytes }
}
