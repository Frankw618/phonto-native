import Foundation

/// A destination names a surviving item, never a view edge or mutable index.
enum ReorderInsertion: Equatable, Sendable {
    case before(String)
    case end
}

/// Stable-ID order semantics shared by the native collection and AppStore.
/// This module has no layout, drag-session, persistence, or rendering state.
enum LibraryOrder {
    /// Native slots refer to the unmodified collection, including the retained
    /// source cell. Its two adjacent slots both leave the order unchanged.
    /// The caller validates source identity when its item snapshot changes.
    static func changedInsertionIndex(sourceIndex: Int, proposedIndex: Int, itemCount: Int) -> Int? {
        guard itemCount > 0, sourceIndex >= 0, sourceIndex < itemCount,
              proposedIndex >= 0, proposedIndex <= itemCount,
              proposedIndex != sourceIndex, proposedIndex != sourceIndex + 1 else { return nil }
        return proposedIndex
    }

    static func reorderedIDs(_ orderedIDs: [String], dragging draggedID: String, to insertion: ReorderInsertion) -> [String]? {
        guard validOrder(orderedIDs, dragging: draggedID) else { return nil }
        var remaining = orderedIDs.filter { $0 != draggedID }
        switch insertion {
        case .before(let target):
            guard let index = remaining.firstIndex(of: target) else { return nil }
            remaining.insert(draggedID, at: index)
        case .end:
            remaining.append(draggedID)
        }
        return remaining
    }

    private static func validOrder(_ ids: [String], dragging id: String) -> Bool {
        ids.contains(id) && Set(ids).count == ids.count
    }
}
