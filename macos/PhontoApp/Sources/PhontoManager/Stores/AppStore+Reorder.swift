import Foundation
import PhontoCore

extension AppStore {
    var isReordering: Bool { reorderDraft != nil }
    var reorderDirty: Bool { reorderDraft.map { $0 != items.map(\.id) } ?? false }
    var canBeginReorder: Bool {
        mayMutate && items.count > 1 && libraryFilter == .all && !collectionsPresented && !editorPresented && previewItem == nil &&
        renameCandidate == nil && deleteCandidate == nil && restoreCandidate == nil && adoptCandidate == nil
    }
    var canSaveReorder: Bool { isReordering && backendIdle }
    var orderedItems: [WallpaperItem] {
        guard let reorderDraft else { return items }
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        return reorderDraft.compactMap { byID[$0] }
    }

    @discardableResult func beginReorder() -> Bool {
        guard canBeginReorder else { return false }
        search = ""; page = .wallpapers; reorderDraft = items.map(\.id)
        // The mode gates runQueue without changing the user's pause preference.
        return true
    }

    func moveReorderItem(id: String, before target: String?) {
        guard canSaveReorder, let ids = reorderDraft, target != id,
              let draft = LibraryOrder.reorderedIDs(ids, dragging: id,
                  to: target.map(ReorderInsertion.before) ?? .end) else { return }
        if draft != ids { reorderDraft = draft }
    }

    @discardableResult func activateReorderDrag(_ payload: ReorderDragPayload) -> Bool {
        guard items.contains(where: { $0.id == payload.id }) else { return false }
        if !isReordering, !beginReorder() { return false }
        guard canSaveReorder, reorderDraft?.contains(payload.id) == true else { return false }
        if reorderDrag != payload { reorderDrag = payload }
        return true
    }

    func acceptsReorderDrag(_ payload: ReorderDragPayload) -> Bool {
        canSaveReorder && payload == reorderDrag && reorderDraft?.contains(payload.id) == true
    }

    @discardableResult func performReorderDrop(_ payload: ReorderDragPayload, before target: String?) -> Bool {
        guard acceptsReorderDrag(payload), target == nil || reorderDraft?.contains(target!) == true else { return false }
        moveReorderItem(id: payload.id, before: target)
        endReorderDrag(token: payload.token)
        return true
    }

    func endReorderDrag(token: UUID? = nil) {
        guard token == nil || reorderDrag?.token == token else { return }
        reorderDrag = nil
    }

    @discardableResult func cancelReorder(resumeQueue: Bool = true) -> Task<Void, Never>? {
        guard isReordering, !operationActive, !quitPending else { return nil }
        reorderDraft = nil; endReorderDrag()
        return resumeQueue ? runQueue() : nil
    }

    @discardableResult func confirmReorder(quitAfterSaving: Bool = false) -> Task<Void, Never>? {
        guard canSaveReorder, let ids = reorderDraft else { return nil }
        guard reorderDirty else { return cancelReorder(resumeQueue: !quitAfterSaving) }
        operationActive = true; endReorderDrag()
        if quitAfterSaving { beginDeferredQuit(cancelPendingJobs: false) }
        return Task {
            var saved = false
            do {
                let result = try await client.run(BackendArguments.reorder(ids: ids), command: .reorder)
                // Result validation occurs before the draft is discarded. A later
                // list failure must not offer to submit an already saved order.
                backupID = result.backupID
                notice = result.status == "unchanged" ? L10n.text("ui.notice.order_unchanged") : L10n.text("ui.notice.order_saved")
                recordCleanup(result)
                reorderDraft = nil
                saved = true
                if quitAfterSaving { stopPending() }
                await loadLibrary()
            } catch {
                show(error)
                cancelQuitAfterReorderFailure()
            }
            operationActive = false
            finishDeferredQuit()
            if saved { runQueue() }
        }
    }

    func reconcileReorderDraft() {
        guard let draft = reorderDraft else { return }
        let ids = items.map(\.id), present = Set(ids), drafted = Set(draft)
        reorderDraft = draft.filter { present.contains($0) } + ids.filter { !drafted.contains($0) }
        if let reorderDrag, !present.contains(reorderDrag.id) { endReorderDrag() }
    }
}
