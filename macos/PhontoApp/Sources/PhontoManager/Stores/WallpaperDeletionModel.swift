import Foundation
import Observation
import PhontoCore

@MainActor @Observable
final class WallpaperDeletionModel {
    let item: WallpaperItem
    let replacement: VersionReplacement?
    var choices: [WallpaperDeletionChoice] = []
    var loaded = false
    var busy = false
    var failure: BackendFailure?
    var detailsExpanded = false
    var rulesWereSaved = false
    @ObservationIgnored private let storage: AutomationStore
    private let canManageServices: Bool
    @ObservationIgnored private let coordinator: WallpaperDeletionCoordinator
    @ObservationIgnored private var snapshot: AutomationDocument?
    @ObservationIgnored private var reportedLibraryFailure: BackendFailure?

    init(item: WallpaperItem, automation: AutomationViewModel, replacement: VersionReplacement? = nil) {
        self.replacement = replacement
        canManageServices = automation.canManageServices
        self.item = item; storage = automation.storage
        coordinator = WallpaperDeletionCoordinator(storage: automation.storage, service: automation.service,
            manualSelection: automation.manualSelection)
    }

    private var plan: WallpaperDeletionPlan {
        var plan = WallpaperDeletionPlan(targetID: item.id, original: snapshot, replacement: replacement)
        plan.choices = choices
        return plan
    }

    var emptyPresetNames: [String] { plan.emptyPresetNames }
    var disablesAutomation: Bool { plan.disablesAutomation }

    func load() {
        guard !busy else { return }
        loaded = false
        do {
            snapshot = try storage.loadRules()
            choices = WallpaperDeletionPlan(targetID: item.id, original: snapshot, replacement: replacement).choices
            // Linked removal or replacement can disable a preset and stop
            // its agent. Refuse before saving rules or changing the library.
            guard choices.isEmpty || canManageServices else {
                failure = BackendFailure(code: "automation_blocked", message: "Review this linked wallpaper in the installed app.",
                                         detailKey: "automation.install_required")
                return
            }
            failure = nil; detailsExpanded = false; loaded = true
        } catch {
            failure = BackendFailure(code: "automation_blocked", message: error.localizedDescription)
        }
    }

    func canConfirm(items: [WallpaperItem]) -> Bool {
        guard loaded, !busy, items.contains(where: { $0.id == item.id && $0.canDelete && $0.selection == "not_selected" }) else { return false }
        do { _ = try plan.resolved(items: items, now: Date()); return true }
        catch { return false }
    }

    @discardableResult func reviewAgain(library: AppStore, automation: AutomationViewModel) -> Task<Void, Never>? {
        guard !busy, !automation.busy, let refresh = library.refresh() else { return nil }
        busy = true; loaded = false
        return Task {
            await refresh.value
            busy = false
            if let error = library.libraryRefreshFailure {
                failure = error
            } else {
                if let reportedLibraryFailure, library.failure == reportedLibraryFailure { library.dismissFailure() }
                reportedLibraryFailure = nil
                load()
            }
        }
    }

    @discardableResult func confirm(library: AppStore, automation: AutomationViewModel) -> Task<Void, Never>? {
        guard canConfirm(items: library.items), library.mayMutate,
              !automation.busy, !automation.hasPresentedEditor else { return nil }
        let reviewed = plan
        busy = true; failure = nil; detailsExpanded = false
        library.operationActive = true; automation.busy = true
        if library.previewItem?.id == item.id { library.previewItem = nil }
        return Task {
            let outcome = await coordinator.remove(reviewed, backend: library.client)
            rulesWereSaved = rulesWereSaved || outcome.rulesWereSaved
            if let removed = outcome.removed {
                library.backupID = removed.backupID
                library.deletionUndo = outcome.undo
                if let replacement {
                    library.organization.transferMembership(from: item.id, to: replacement.replacement.id)
                    library.notice = L10n.text("reprocess.done")
                } else { library.notice = L10n.text("ui.notice.deleted") }
                library.recordCleanup(removed)
                library.deleteCandidate = nil
                // A post-delete service/refresh failure cannot relabel the
                // committed resource removal as a failed deletion.
                if let warning = outcome.failure { library.show(warning) }
            } else {
                failure = outcome.failure
                if let error = outcome.failure {
                    library.show(error); reportedLibraryFailure = error
                }
                loaded = false
            }
            await library.loadLibrary()
            if outcome.positioned, outcome.removed == nil, let replacement,
               library.items.contains(where: { $0.id == item.id }),
               library.items.contains(where: { $0.id == replacement.replacement.id }) {
                library.notice = L10n.text("reprocess.positioned")
            }
            automation.busy = false
            automation.refresh()
            library.operationActive = false; busy = false
            library.finishDeferredQuit()
            library.runQueue()
        }
    }
}
