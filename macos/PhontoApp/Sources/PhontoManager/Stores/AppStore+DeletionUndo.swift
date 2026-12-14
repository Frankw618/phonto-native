import Foundation
import PhontoCore

extension AppStore {
    var undoDeletionID: String? {
        guard backendState == "ready", let id = backupID, id.hasPrefix("txn-undo-") else { return nil }
        return id
    }

    /// Use the same manual barrier as deletion. Restore the catalog first. Rules
    /// may be restored only for the exact post-deletion document and a healthy
    /// restored target. A later user edit always wins.
    @discardableResult
    func undoDeletion(_ id: String, automation: AutomationViewModel) -> Task<Void, Never>? {
        guard id == undoDeletionID, !automation.busy, !automation.hasPresentedEditor, mayMutate else { return nil }
        let rules = deletionUndo.flatMap { $0.backupID == id ? $0 : nil }
        automation.busy = true
        confirmUndoID = nil
        return runExternalOperation { [self] in
            var barrier: AutomationManualRequest?
            var committed = false
            var warning: Error?
            do {
                barrier = try await automation.manualSelection.begin(purpose: .libraryMutation, timeout: .seconds(30))
                let expected = try automation.storage.loadRules()
                try await automation.storage.withRulesTransaction(expected: expected) { transaction in
                    let preview = try await client.run(BackendArguments.restore(id: id, dryRun: true), command: .restore)
                    guard preview.status == "planned", preview.backupID == id else { throw undoInvalid() }
                    let result = try await client.run(BackendArguments.restore(id: id, dryRun: false), command: .restore)
                    guard result.status == "restored", (result.restoredID ?? result.backupID) == id else { throw undoInvalid() }
                    committed = true
                    deletionUndo = nil
                    backupID = nil
                    recordCleanup(result)
                    notice = L10n.text("deletion.undo_done")
                    if let rules, var original = rules.before {
                        guard rules.after == expected else {
                            notice = L10n.text("deletion.undo_media_only")
                            return
                        }
                        let listed = try await client.listAfterWriter()
                        guard listed.backendState == "ready",
                              listed.items?.contains(where: { $0.id == rules.targetID && $0.isAvailableAsAutomationTarget }) == true else {
                            notice = L10n.text("deletion.undo_media_only")
                            return
                        }
                        // Never restart a disabled helper or replay an old alignment.
                        original.globalEnabled = expected?.globalEnabled == true
                        original.alignmentRequest = nil
                        try transaction.save(original)
                        notice = L10n.text("deletion.undo_rules_done")
                    }
                }
            } catch {
                warning = error
                if committed { notice = L10n.text("deletion.undo_media_only") }
            }
            if let barrier {
                do { try automation.manualSelection.complete(barrier, at: Date()) }
                catch { automation.manualSelection.abandon(); warning = error }
            }
            await loadLibrary()
            if let warning { show(warning) }
            automation.busy = false
            automation.refresh()
        }
    }

    private func undoInvalid() -> BackendFailure {
        BackendFailure(code: "protocol_error", message: "The deletion restore result could not be verified.")
    }
}
