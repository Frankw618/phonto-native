import PhontoCore
import OSLog
import SwiftUI
import UniformTypeIdentifiers

/// Shared with UTExportedTypeDeclarations in the app's Info.plist. It is data,
/// not a filename or text. Native session/token checks authorize an internal
/// move; application-external drag operations are disabled below.
struct ReorderDragPayload: Codable, Equatable, Identifiable, Sendable, Transferable {
    static let contentType = UTType(exportedAs: "local.frank.phonto.library-reorder", conformingTo: .data)
    let id: String
    let token: UUID

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(contentType: contentType) { payload in
            try JSONEncoder().encode(payload)
        } importing: { data in
            try JSONDecoder().decode(Self.self, from: data)
        }
    }
}

let reorderDragLogger = Logger(subsystem: "local.frank.phonto.manager", category: "LibraryReorder")

/// Owned by the stable library, never by a lazily mounted source card. Clearing
/// search can move that card offscreen before the native session has ended.
@MainActor struct ReorderDragSessions<SessionID: Hashable> {
    private(set) var offeredToken = UUID()
    private var sessions: [SessionID: ReorderDragPayload] = [:]

    mutating func begin(_ sessionID: SessionID, itemIDs: [String], store: AppStore) -> Bool {
        guard sessions[sessionID] == nil, itemIDs.count == 1, let id = itemIDs.first else { return false }
        guard let payload = store.offeredReorderDrag(id: id, token: offeredToken) else { return false }
        // A new native drag supersedes any prior move still waiting for its
        // typed delivery. Later end/transfer events carry their old session ID.
        for previous in sessions.values { store.endReorderDrag(token: previous.token) }
        sessions = [:]
        guard store.activateReorderDrag(payload) else { return false }
        sessions[sessionID] = payload
        return true
    }

    mutating func end(_ sessionID: SessionID, moved: Bool, store: AppStore) {
        guard let payload = sessions[sessionID] else { return }
        if offeredToken == payload.token { offeredToken = UUID() }
        // A typed drop loads its representation asynchronously. A successful
        // native move can end before its typed callback; retain that token
        // until the typed destination consumes it. Escape/forbidden end immediately.
        if !moved {
            sessions[sessionID] = nil
            store.endReorderDrag(token: payload.token)
        }
    }

    mutating func transferred(_ sessionID: SessionID, store: AppStore) {
        guard let payload = sessions[sessionID] else { return }
        // This only says the source provided data, not that the destination's
        // action already ran. Keep pending authorization if it is still active;
        // the typed action, explicit cancel, or next native drag consumes it.
        if store.reorderDrag != payload {
            // The target may run before the source's ended event. Rotate now
            // before removing the only record of that consumed token.
            if offeredToken == payload.token { offeredToken = UUID() }
            sessions[sessionID] = nil
        }
    }

    mutating func cancelAll(store: AppStore) {
        for payload in sessions.values { store.endReorderDrag(token: payload.token) }
        sessions = [:]; offeredToken = UUID()
    }
}

/// The typed destination calls this with the actual decoded payload. Neither
/// advertised pasteboard types nor the presence of a drag authorize a move.
@MainActor enum ReorderTypedDrop {
    @discardableResult static func receive(_ payloads: [ReorderDragPayload], store: AppStore, target: String?, after: Bool = false) -> Bool {
        guard payloads.count == 1, let payload = payloads.first else {
            reorderDragLogger.notice("Typed reorder drop rejected; expected one item")
            return false
        }
        var before = target
        if let target, after {
            guard let ids = store.reorderDraft, let index = ids.firstIndex(of: target) else { return false }
            before = ids.dropFirst(index + 1).first { $0 != payload.id }
        }
        let accepted = withAnimation(.easeInOut(duration: 0.16)) { store.performReorderDrop(payload, before: before) }
        reorderDragLogger.notice("Typed reorder drop completed; accepted=\(accepted, privacy: .public)")
        return accepted
    }
}

/// A modifier, rather than an overlay, leaves normal card buttons hittable.
/// The same modern Transferable API handles sources and destinations.
struct ReorderDropTarget: ViewModifier {
    let store: AppStore
    var target: String? = nil
    var divideCard = false
    @State private var width: CGFloat = 0
    @State private var isTargeted = false
    @State private var insertAfter = false

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .dropDestination(for: ReorderDragPayload.self, isEnabled: store.canSaveReorder) { payloads, session in
                isTargeted = false
                ReorderTypedDrop.receive(payloads, store: store, target: target, after: divideCard && session.location.x > width / 2)
            }
            .dropConfiguration { _ in
                DropConfiguration(operation: store.canSaveReorder && store.reorderDrag != nil ? .move : .forbidden)
            }
            .onDropSessionUpdated { session in
                switch session.phase {
                case .entering, .active:
                    isTargeted = store.canSaveReorder && store.reorderDrag != nil
                    insertAfter = divideCard && session.location.x > width / 2
                case .exiting, .ended, .dataTransferCompleted: isTargeted = false
                @unknown default: isTargeted = false
                }
            }
            .overlay(alignment: insertAfter ? .trailing : .leading) {
                if divideCard && isTargeted && store.reorderDrag != nil {
                    RoundedRectangle(cornerRadius: 2).fill(.tint).frame(width: 4).padding(.vertical, 4).allowsHitTesting(false)
                }
            }
    }
}

struct ReorderableCard<Content: View>: View {
    let store: AppStore
    let itemID: String
    let offeredToken: UUID
    @ViewBuilder var content: Content

    var body: some View {
        content
            // SwiftUI may prefetch this during layout or accessibility queries.
            .draggable(ReorderDragPayload.self) { store.offeredReorderDrag(id: itemID, token: offeredToken) }
            .dragConfiguration(DragConfiguration(
                operationsWithinApp: .init(allowCopy: false, allowMove: true),
                operationsOutsideApp: .init(allowCopy: false)))
            .modifier(ReorderDropTarget(store: store, target: itemID, divideCard: true))
            .accessibilityHint(store.isReordering ? L10n.text("ui.reorder.active_hint") : L10n.text("ui.reorder.hint"))
    }
}
