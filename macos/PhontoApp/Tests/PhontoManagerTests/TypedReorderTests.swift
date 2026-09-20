import AppKit
import CoreTransferable
import Foundation
import Testing
import UniformTypeIdentifiers
import PhontoCore
@testable import PhontoManager

@Test func reorderTypeIsDiscoverableByNativeExportEnumeration() {
    #expect(ReorderDragPayload.exportedContentTypes().contains(ReorderDragPayload.contentType))
}

private struct NoTypedReorderIO: WallpaperBackend {
    func run(_ arguments: [String], expectedCommand: String, progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        throw BackendFailure(code: "unexpected_test_io", message: "Typed drag tests cannot mutate a wallpaper catalog")
    }
}

@MainActor private func typedReorderStore() throws -> AppStore {
    let store = AppStore(client: NoTypedReorderIO())
    for id in ["first", "second", "third"] {
        store.items.append(try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: [
            "id": id, "name": id, "resource_state": "ready", "selection": "not_selected", "can_delete": true
        ])))
    }
    return store
}

@MainActor private func transferredPayload(_ provider: NSItemProvider) async throws -> ReorderDragPayload {
    try await withCheckedThrowingContinuation { continuation in
        _ = provider.loadTransferable(type: ReorderDragPayload.self) { continuation.resume(with: $0) }
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func typedTransferableRoundTripReachesTheActualDropHandler() async throws {
    let store = try typedReorderStore()
    var sessions = ReorderDragSessions<UUID>()
    let id = UUID()
    let offered = try #require(store.offeredReorderDrag(id: "first", token: sessions.offeredToken))
    #expect(!store.isReordering)
    let provider = NSItemProvider()
    provider.register(offered)
    let decoded = try await transferredPayload(provider)
    #expect(decoded == offered && !store.isReordering)
    let began1 = sessions.begin(id, itemIDs: [offered.id], store: store)
    #expect(began1)
    #expect(ReorderTypedDrop.receive([decoded], store: store, target: "second", after: true))
    #expect(store.reorderDraft == ["second", "first", "third"] && store.reorderDrag == nil)
    sessions.end(id, moved: true, store: store)
    sessions.transferred(id, store: store)
    #expect(!store.acceptsReorderDrag(decoded))
}

@Test(.timeLimit(.minutes(1))) @MainActor func invalidAndExternalTransferablesCannotReachAnAuthorizedMove() async throws {
    let store = try typedReorderStore()
    let payload = try #require(store.beginReorderDrag(id: "first"))
    let provider = NSItemProvider()
    provider.register("external text")
    do {
        _ = try await transferredPayload(provider)
        Issue.record("A text representation must not decode as a reorder payload")
    } catch { }
    #expect(!ReorderTypedDrop.receive([], store: store, target: nil))
    #expect(!ReorderTypedDrop.receive([payload, payload], store: store, target: nil))
    #expect(!ReorderTypedDrop.receive([ReorderDragPayload(id: payload.id, token: UUID())], store: store, target: nil))
    #expect(store.reorderDraft == ["first", "second", "third"])
}

@Test @MainActor func typedDropsRemainAuthorizedAcrossBothNativeCompletionOrders() throws {
    for sourceEndsFirst in [false, true] {
        let store = try typedReorderStore()
        var sessions = ReorderDragSessions<UUID>()
        let id = UUID(), offered = try #require(store.offeredReorderDrag(id: "first", token: sessions.offeredToken))
        let began2 = sessions.begin(id, itemIDs: [offered.id], store: store)
        #expect(began2)
        if sourceEndsFirst {
            sessions.end(id, moved: true, store: store)
            sessions.transferred(id, store: store)
            #expect(store.acceptsReorderDrag(offered))
        }
        #expect(ReorderTypedDrop.receive([offered], store: store, target: nil))
        if !sourceEndsFirst {
            sessions.end(id, moved: true, store: store)
            sessions.transferred(id, store: store)
        }
        #expect(store.reorderDraft == ["second", "third", "first"] && store.reorderDrag == nil)
    }
}

@Test @MainActor func stableLibrarySessionRejectsLateOldEndsDropsAndCancelledDelivery() throws {
    let store = try typedReorderStore()
    store.search = "third"
    var sessions = ReorderDragSessions<UUID>()
    let oldID = UUID(), old = try #require(store.offeredReorderDrag(id: "third", token: sessions.offeredToken))
    let began3 = sessions.begin(oldID, itemIDs: [old.id], store: store)
    #expect(began3)
    // Source card can leave the visible lazy grid when this search clears;
    // the stable library still owns its session and cancellation route.
    #expect(store.search.isEmpty && store.items.count == 3)
    sessions.end(oldID, moved: true, store: store)
    let newID = UUID(), new = try #require(store.offeredReorderDrag(id: "first", token: sessions.offeredToken))
    let began4 = sessions.begin(newID, itemIDs: [new.id], store: store)
    #expect(began4)
    sessions.end(oldID, moved: false, store: store)
    sessions.transferred(oldID, store: store)
    #expect(store.acceptsReorderDrag(new))
    #expect(!ReorderTypedDrop.receive([old], store: store, target: nil))
    sessions.end(newID, moved: false, store: store)
    #expect(!ReorderTypedDrop.receive([new], store: store, target: nil))
    #expect(store.reorderDraft == ["first", "second", "third"])
    let lastID = UUID(), last = try #require(store.offeredReorderDrag(id: "second", token: sessions.offeredToken))
    let began5 = sessions.begin(lastID, itemIDs: [last.id], store: store)
    #expect(began5)
    sessions.cancelAll(store: store)
    #expect(!ReorderTypedDrop.receive([last], store: store, target: nil))
}

@Test @MainActor func quittingInvalidatesPendingTypedDeliveryWithoutMovingTheDraft() throws {
    let store = try typedReorderStore()
    var sessions = ReorderDragSessions<UUID>()
    let id = UUID(), offered = try #require(store.offeredReorderDrag(id: "first", token: sessions.offeredToken))
    let began6 = sessions.begin(id, itemIDs: [offered.id], store: store)
    #expect(began6)
    sessions.end(id, moved: true, store: store)
    store.requestQuitAfterCurrent()
    #expect(!ReorderTypedDrop.receive([offered], store: store, target: nil))
    #expect(store.reorderDraft == ["first", "second", "third"])
}

@Test func reorderTypeIsDeclaredAsPrivateDataInTheApplication() throws {
    // SwiftPM's helper does not carry the application Info.plist. Check the
    // shipped declaration here; the installed app logs runtime conformance at
    // native session start, after Launch Services has registered this bundle.
    var directory = URL(fileURLWithPath: #filePath)
    for _ in 0..<3 { directory.deleteLastPathComponent() }
    let plist = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: directory.appendingPathComponent("Info.plist")), format: nil) as? [String: Any])
    let declarations = try #require(plist["UTExportedTypeDeclarations"] as? [[String: Any]])
    let declaration = try #require(declarations.first { $0["UTTypeIdentifier"] as? String == ReorderDragPayload.contentType.identifier })
    #expect(declaration["UTTypeConformsTo"] as? [String] == [UTType.data.identifier])
}


@Test @MainActor func consumedTransferBeforeSourceEndRotatesTokenForSameItemNextDrag() throws {
    let store = try typedReorderStore()
    var sessions = ReorderDragSessions<UUID>()
    let oldID = UUID(), old = try #require(store.offeredReorderDrag(id: "first", token: sessions.offeredToken))
    let firstBegan = sessions.begin(oldID, itemIDs: [old.id], store: store)
    #expect(firstBegan)
    #expect(ReorderTypedDrop.receive([old], store: store, target: nil))
    sessions.transferred(oldID, store: store)
    sessions.end(oldID, moved: true, store: store)
    let newID = UUID(), new = try #require(store.offeredReorderDrag(id: "first", token: sessions.offeredToken))
    #expect(new.token != old.token)
    let nextBegan = sessions.begin(newID, itemIDs: [new.id], store: store)
    #expect(nextBegan)
    #expect(!ReorderTypedDrop.receive([old], store: store, target: "second"))
    #expect(store.acceptsReorderDrag(new))
    #expect(ReorderTypedDrop.receive([new], store: store, target: "second"))
    #expect(store.reorderDraft == ["first", "second", "third"])
}
