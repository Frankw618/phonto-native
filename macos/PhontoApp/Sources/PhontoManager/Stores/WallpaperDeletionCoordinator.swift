import Foundation
import PhontoCore

struct WallpaperDeletionChoice: Identifiable, Equatable {
    enum Action: Hashable { case removeRule, replaceWallpaper }
    let id: UUID
    let presetID: UUID
    let presetName: String
    let ruleNumber: Int
    let trigger: AutomationTrigger
    var action = Action.removeRule
    var replacementID = ""
}

/// The confirmation owns an exact rules snapshot. A changed preset must be
/// reviewed again, including when the original wallpaper had no references.
@MainActor struct WallpaperDeletionPlan {
    let targetID: String
    let original: AutomationDocument?
    let replacement: VersionReplacement?
    var choices: [WallpaperDeletionChoice]

    init(targetID: String, original: AutomationDocument?, replacement: VersionReplacement? = nil) {
        self.targetID = targetID; self.original = original; self.replacement = replacement
        choices = (original?.presets ?? []).flatMap { preset in
            preset.rules.enumerated().compactMap { index, rule in
                guard rule.targetID.caseInsensitiveCompare(targetID) == .orderedSame else { return nil }
                let name = preset.id == AutomationDocument.defaultPresetID && preset.name == AutomationDocument.defaultPresetName
                    ? L10n.text("automation.preset_default") : preset.name
                return WallpaperDeletionChoice(id: rule.id, presetID: preset.id, presetName: name,
                    ruleNumber: index + 1, trigger: rule.trigger,
                    action: replacement == nil ? .removeRule : .replaceWallpaper,
                    replacementID: replacement?.replacement.id ?? "")
            }
        }
    }

    var emptyPresetNames: [String] {
        (original?.presets ?? []).compactMap { preset in
            guard !preset.rules.isEmpty, preset.rules.allSatisfy({ rule in
                choices.contains { $0.id == rule.id && $0.action == .removeRule }
            }) else { return nil }
            return choices.first { $0.presetID == preset.id }?.presetName
        }
    }

    var disablesAutomation: Bool {
        guard let original, original.globalEnabled, let active = original.activePreset, !active.rules.isEmpty else { return false }
        return active.rules.allSatisfy { rule in choices.contains { $0.id == rule.id && $0.action == .removeRule } }
    }

    func resolved(items: [WallpaperItem], now: Date) throws -> AutomationDocument? {
        if let replacement {
            try replacement.validate(items)
            guard replacement.original.id == targetID, choices.allSatisfy({
                $0.action == .replaceWallpaper && $0.replacementID == replacement.replacement.id
            }) else { throw AutomationStoreError.revisionConflict }
        }
        let expected = WallpaperDeletionPlan(targetID: targetID, original: original).choices
        guard choices.count == expected.count, Set(choices.map(\.id)).count == choices.count,
              choices.allSatisfy({ choice in expected.contains { $0.id == choice.id && $0.presetID == choice.presetID } }) else {
            throw AutomationStoreError.revisionConflict
        }
        guard var updated = original else { return nil }
        for choice in choices where choice.action == .replaceWallpaper {
            guard choice.replacementID.caseInsensitiveCompare(targetID) != .orderedSame,
                  items.contains(where: { $0.id == choice.replacementID && $0.isAvailableAsAutomationTarget }) else {
                throw BackendFailure(code: "invalid_input", message: "The replacement wallpaper is no longer available.",
                    detailKey: "deletion.replacement_unavailable")
            }
        }
        let byID = Dictionary(uniqueKeysWithValues: choices.map { ($0.id, $0) })
        for index in updated.presets.indices {
            updated.presets[index].rules = updated.presets[index].rules.compactMap { rule in
                guard let choice = byID[rule.id] else { return rule }
                guard choice.action == .replaceWallpaper else { return nil }
                var replacement = rule
                replacement.targetID = choice.replacementID
                return replacement
            }
        }
        if choices.contains(where: { $0.presetID == updated.activePresetID }) {
            if updated.rules.isEmpty {
                updated.globalEnabled = false; updated.alignmentRequest = nil
            } else if updated.globalEnabled {
                updated.requestAlignment(at: now)
            }
        }
        try updated.validate()
        return updated
    }
}

/// In-memory rule snapshots are never copied into the catalog or a deletion journal.
/// After a restart the media can still be restored without touching rule edits.
struct DeletionUndo {
    let backupID: String
    let targetID: String
    let before: AutomationDocument?
    let after: AutomationDocument?
}

struct WallpaperDeletionOutcome {
    var undo: DeletionUndo?
    var positioned = false
    var removed: BackendEvent?
    var rulesWereSaved = false
    var failure: BackendFailure?
}

/// Resolve references before removing resources, while the agent is drained and
/// the rules lease excludes competing edits. If removal becomes uncertain, keep
/// the saved resolutions: restoring references could point at deleted resources.
@MainActor final class WallpaperDeletionCoordinator {
    private let storage: AutomationStore
    private let service: any AutomationServiceManaging
    private let manualSelection: any AutomationManualSelectionManaging
    private let now: () -> Date
    private var running = false

    init(storage: AutomationStore, service: any AutomationServiceManaging,
         manualSelection: any AutomationManualSelectionManaging, now: @escaping () -> Date = Date.init) {
        self.storage = storage; self.service = service; self.manualSelection = manualSelection; self.now = now
    }

    func remove(_ plan: WallpaperDeletionPlan, backend: any WallpaperBackend) async -> WallpaperDeletionOutcome {
        guard !running, !Task.isCancelled else {
            return WallpaperDeletionOutcome(failure: BackendFailure(code: "busy", message: "Wallpaper deletion is already running or was cancelled before starting."))
        }
        running = true
        // Caller cancellation cannot release either lease before a started
        // backend write has returned its naturally drained terminal outcome.
        let operation = Task { await perform(plan, backend: backend) }
        let result = await operation.value
        running = false
        return result
    }

    private func perform(_ plan: WallpaperDeletionPlan, backend: any WallpaperBackend) async -> WallpaperDeletionOutcome {
        var outcome = WallpaperDeletionOutcome()
        var request: AutomationManualRequest?
        var mustStop = false
        do {
            request = try await manualSelection.begin(purpose: .libraryMutation, timeout: .seconds(30))
            try await storage.withRulesTransaction(expected: plan.original) { transaction in
                let listed = try await backend.listAfterWriter()
                guard listed.backendState == "ready", let items = listed.items else {
                    throw BackendFailure(code: "backend_unavailable", message: "Refresh the wallpaper library before deleting this wallpaper.")
                }
                guard let target = items.first(where: { $0.id == plan.targetID }) else {
                    throw BackendFailure(code: "not_found", message: "The wallpaper is no longer in the library. Refresh and review again.")
                }
                guard target.canDelete, target.selection == "not_selected" else {
                    throw BackendFailure(code: target.selection == "selected" ? "in_use" : "selection_unknown",
                        message: "This wallpaper cannot be deleted at this time.", detail: target.usageGuidance)
                }
                let resolved = try plan.resolved(items: items, now: now())
                if resolved != transaction.snapshot || plan.replacement != nil {
                    _ = try await backend.run(BackendArguments.remove(id: plan.targetID, dryRun: true), command: .remove)
                }
                if let change = plan.replacement {
                    let order = change.positionedOrder()
                    if order != change.reviewedOrder {
                        _ = try await backend.run(BackendArguments.reorder(ids: order, dryRun: true), command: .reorder)
                        _ = try await backend.run(BackendArguments.reorder(ids: order), command: .reorder)
                        outcome.positioned = true
                    }
                    // Recheck both versions after the independent order commit.
                    let fresh = try await backend.listAfterWriter()
                    guard fresh.backendState == "ready", let current = fresh.items, current.map(\.id) == order,
                          let new = current.first(where: { $0.id == change.replacement.id }),
                          let old = current.first(where: { $0.id == plan.targetID }),
                          new.isReadyForActivation, new.name == change.replacement.name, new.processing == change.replacement.processing,
                          new.storage == change.replacement.storage, old.name == target.name, old.canDelete,
                          old.selection == "not_selected", old.storage == target.storage, old.processing == target.processing else {
                        throw BackendFailure(code: "catalog_changed", message: "The reviewed replacement is no longer current.")
                    }
                }
                if let updated = resolved, updated != transaction.snapshot {
                    let saved = try transaction.save(updated, now: now())
                    outcome.rulesWereSaved = true
                    mustStop = saved.activePreset?.rules.isEmpty == true && plan.choices.contains { $0.presetID == saved.activePresetID }
                }
                let removed: BackendEvent
                do {
                    removed = try await backend.run(BackendArguments.remove(id: plan.targetID, keepUndo: true), command: .remove)
                } catch {
                    // Read again only for definitive failures. An interrupted or
                    // ambiguous writer may still own recovery and must not be replayed.
                    if let issue = error as? BackendFailure, outcome.rulesWereSaved,
                       ["busy", "in_use", "selection_unknown", "unsafe_entry", "catalog_changed", "io_error", "helper_missing"].contains(issue.code),
                       plan.original != nil,
                       let fresh = try? await backend.listAfterWriter(),
                       fresh.backendState == "ready", let live = fresh.items?.first(where: { $0.id == target.id }),
                       live.isAvailableAsAutomationTarget, live.videoPath == target.videoPath,
                       live.processing == target.processing, live.storage == target.storage, live.name == target.name {
                        do {
                            try transaction.compensateVerifiedFailure()
                            mustStop = false
                            outcome.rulesWereSaved = false
                        } catch {
                            outcome.failure = issue
                            append(error, to: &outcome)
                            return
                        }
                    }
                    throw error
                }
                guard removed.status == "removed", removed.assetID == plan.targetID else {
                    throw BackendFailure(code: "protocol_error", message: "The wallpaper deletion outcome could not be confirmed. Refresh the library before retrying.")
                }
                outcome.removed = removed
                if let id = removed.backupID, id.hasPrefix("txn-undo-") {
                    outcome.undo = DeletionUndo(backupID: id, targetID: plan.targetID,
                        before: outcome.rulesWereSaved ? plan.original : nil,
                        after: outcome.rulesWereSaved ? transaction.snapshot : nil)
                }
            }
        } catch { outcome.failure = failure(error) }

        // stopAndUnregister publishes under rules.lock, so it must run after
        // the transaction releases that lease and before releasing the barrier.
        if mustStop {
            do { try await service.stopAndUnregister(timeout: .seconds(30)) }
            catch { append(error, to: &outcome) }
        }
        if let request {
            do { try manualSelection.complete(request, at: now()) }
            catch { append(error, to: &outcome); manualSelection.abandon() }
        }
        return outcome
    }

    private func failure(_ error: Error) -> BackendFailure {
        if let failure = error as? BackendFailure { return failure }
        return BackendFailure(code: "automation_blocked", message: error.localizedDescription)
    }

    private func append(_ error: Error, to outcome: inout WallpaperDeletionOutcome) {
        let next = failure(error)
        guard let previous = outcome.failure else { outcome.failure = next; return }
        outcome.failure = BackendFailure(code: previous.code, message: previous.message,
            backupID: previous.backupID, detail: [previous.detail, next.message].compactMap { $0 }.joined(separator: "\n"))
    }
}
