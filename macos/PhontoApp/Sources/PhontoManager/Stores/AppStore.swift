import AppKit
import Observation
import OSLog
import PhontoCore

enum LibraryPage: String, CaseIterable {
    case wallpapers, queue, automation
    var title: String {
        switch self {
        case .wallpapers: L10n.text("ui.library.title")
        case .queue: L10n.text("ui.queue.title")
        case .automation: L10n.text("automation.title")
        }
    }
}
enum DraftAnalysisKind { case frames, loop, comparison }

@MainActor @Observable
final class AppStore {
    var items: [WallpaperItem] = []
    /// A successful refresh rechecks thumbnail identities, including same-path repairs.
    var thumbnailGeneration = UUID()
    var search = ""
    var reorderDraft: [String]?
    var reorderDrag: ReorderDragPayload?
    var page = LibraryPage.wallpapers
    var queue = ImportQueue()
    let preferences: UserDefaults?
    var organization: LibraryPreferences {
        didSet { if organization != oldValue { organization.save(preferences) } }
    }
    var libraryFilter = LibraryFilter.all
    var collectionItem: WallpaperItem?
    var collectionsPresented = false
    var recoveredJobs = Set<UUID>()
    var cancellingJobID: UUID?
    @ObservationIgnored var importTask: Task<BackendEvent, Error>?
    var retryingJobID: UUID?
    var drafts: [VideoDraft] = []
    var editorPresented = false
    var isReading = false
    var isPreparing = false
    var downloadingModel = false
    var preparationText = L10n.text("ui.preparation.reading")
    var operationActive = false
    var quitPending = false
    var backendState = "ready"
    var supportsActivation = false
    var supportsResourceMaintenance = false
    var supportsCatalogUpgrade = false
    var catalogCompatibility = CatalogCompatibility.unknown
    var backupID: String?
    var deletionUndo: DeletionUndo?
    var replacementReview: VersionReplacement?
    var confirmUndoID: String?
    var failure: BackendFailure?
    var libraryRefreshFailure: BackendFailure?
    /// Whether the banners show their technical details; owned here so a new
    /// failure starts collapsed and tests can drive the expanded layout.
    var failureDetailsExpanded = false
    var refreshDetailsExpanded = false
    var notice: String?
    var previewItem: WallpaperItem?
    var deleteCandidate: WallpaperItem?
    /// A drifted entry whose ownership preview passed; the alert confirms with its token.
    var adoptCandidate: WallpaperItem?
    var adoptPlan: BackendEvent?
    var restoreCandidate: String?
    var renameCandidate: WallpaperItem?
    var renameText = ""
    var maintenancePresented = false
    var maintenanceResources = false
    var maintenanceCatalog = false
    var catalogUpgradeReport: CatalogUpgradeReport?
    var catalogUpgradeCompleted = false
    var catalogUpgradeWarning: BackendFailure?
    var catalogReloadWarning: String?
    var catalogUpgradeBackupID: String?
    var resourceMaintenanceIDs: [String] = []
    var resourceMaintenanceReport: ResourceMaintenanceReport?
    var resourceMaintenanceCompleted = false
    var resourceMaintenancePartial = false
    var resourceMaintenanceWarning: BackendFailure?
    var resourcePlaybackReloadWarning: String?
    var maintenanceUninstall = false
    var maintenanceRecover = false
    var maintenanceBusy = false
    var maintenanceReport: MaintenanceReport?
    var maintenanceFailure: BackendFailure?
    var maintenanceApp: UninstallAppSnapshot?
    var maintenanceMessage: String?
    var maintenanceAutomationNeedsStop = false
    var maintenanceProbeNeedsStop = false
    var uninstallReadyToQuit = false
    /// Read-only frame analysis in flight for one draft; never blocks editing.
    var analyzingDraftID: UUID?
    var analysisFraction: Double?
    var analysisKind: DraftAnalysisKind?
    var isAnalysisFinishing = false
    @ObservationIgnored var analysisRequestID: UUID?
    @ObservationIgnored var analysisFlightID: UUID?
    @ObservationIgnored var analysisTask: Task<Void, Never>?
    let client: any WallpaperBackend
    @ObservationIgnored let resourceManualSelection: any AutomationManualSelectionManaging
    let preparation: any VideoPreparing
    @ObservationIgnored private var deferredQuitResponded = false
    @ObservationIgnored var automationOperationIsActive: @MainActor () -> Bool = { false }
    @ObservationIgnored var cancelAutomationAuthorization: @MainActor () -> Void = {}
    private let cancelDeferredQuit: @MainActor () -> Void
    private let completeDeferredQuit: @MainActor () -> Void
    @ObservationIgnored let automationStatus: @MainActor () -> AutomationServiceStatus
    @ObservationIgnored let locationProbeStatus: @MainActor () -> AutomationServiceStatus
    @ObservationIgnored let locationProbeHasRetainedState: @MainActor () -> Bool
    @ObservationIgnored let finishLocationProbe: @MainActor () async throws -> Void
    @ObservationIgnored let stopAutomation: @MainActor () async throws -> Void
    let logger = Logger(subsystem: "local.frank.phonto.manager", category: "Application")

    init(client: any WallpaperBackend = BackendClient.embedded(), preparation: (any VideoPreparing)? = nil,
         preferences: UserDefaults? = nil,
         resourceManualSelection: (any AutomationManualSelectionManaging)? = nil,
         completeDeferredQuit: @escaping @MainActor () -> Void = { NSApp.reply(toApplicationShouldTerminate: true) },
         cancelDeferredQuit: @escaping @MainActor () -> Void = { NSApp.reply(toApplicationShouldTerminate: false) },
         locationProbeStatus: @escaping @MainActor () -> AutomationServiceStatus = { AutomationLocationProbeService().status },
         locationProbeHasRetainedState: @escaping @MainActor () -> Bool = { (try? AutomationLocationProbeService().hasRetainedState()) ?? true },
         finishLocationProbe: @escaping @MainActor () async throws -> Void = { try await AutomationLocationProbeService().unregisterAndClean() },
         automationStatus: @escaping @MainActor () -> AutomationServiceStatus = {
             AutomationService(rootURL: AutomationStore.defaultDirectory).status
         },
         stopAutomation: @escaping @MainActor () async throws -> Void = {
             guard AutomationInstallation.isInstalledManager else {
                 throw BackendFailure(code: "automation_blocked", message: L10n.text("automation.install_required"))
             }
             let storage = AutomationStore(directory: AutomationStore.defaultDirectory)
             do {
                 if var rules = try storage.loadRules(), rules.globalEnabled {
                     let revision = rules.revision; rules.globalEnabled = false
                     try storage.saveRules(rules, expectedRevision: revision)
                 }
             } catch {
                 // Stop is independent from rule decoding. Preserve uncertain
                 // files for the next uninstall preflight instead of overwriting.
             }
             try await AutomationService(rootURL: AutomationStore.defaultDirectory).stopAndUnregister()
         }) {
        self.preferences = preferences
        self.organization = LibraryPreferences.read(preferences)
        self.client = client
        self.resourceManualSelection = resourceManualSelection ?? AutomationManualSelectionGate(rootURL: AutomationStore.defaultDirectory)
        self.preparation = preparation ?? VideoPreparationService(backend: client)
        self.completeDeferredQuit = completeDeferredQuit
        self.cancelDeferredQuit = cancelDeferredQuit
        self.locationProbeStatus = locationProbeStatus
        self.locationProbeHasRetainedState = locationProbeHasRetainedState
        self.finishLocationProbe = finishLocationProbe
        self.automationStatus = automationStatus
        self.stopAutomation = stopAutomation
        if let preferences {
            do {
                let recovered = try QueueCheckpoint.load(from: preferences)
                if !recovered.isEmpty {
                    recoveredJobs = Set(recovered.map(\.id))
                    for job in recovered { queue.append(job) }
                    queue.paused = true
                    page = .queue
                }
            } catch { failure = BackendFailure(code: "invalid_input", message: "Invalid import checkpoint.", detailKey: "queue.checkpoint_invalid") }
        }
    }

    func canEditDraft(id: UUID) -> Bool {
        editorPresented && !isPreparing && !quitPending && !maintenancePresented && drafts.contains { $0.id == id }
    }
    var canPrepareRestore: Bool {
        !operationActive && !isReading && !isPreparing && !isReordering && !quitPending && !maintenancePresented && backendState == "recovery_required" && backupID?.isEmpty == false
    }
    var canConfirmRestore: Bool { canPrepareRestore && restoreCandidate != nil && restoreCandidate == backupID }

    var filteredItems: [WallpaperItem] {
        if isReordering { return orderedItems }
        let source = organization.filtered(items, by: libraryFilter)
        return search.isEmpty ? source : source.filter { $0.name.localizedCaseInsensitiveContains(search) }
    }
    var backendIdle: Bool { !operationActive && !isReading && !isPreparing && backendState == "ready" && libraryRefreshFailure == nil && !quitPending && !maintenancePresented }
    var mayMutate: Bool { backendIdle && !isReordering }
    /// Preparation stays available during an import, but cannot overlap a reorder draft.
    var canPrepareVideos: Bool { !collectionsPresented && !isPreparing && !editorPresented && !quitPending && !isReordering && !maintenancePresented && backendState == "ready" }

    /// Acquire the library gate synchronously for an operation owned by another
    /// model. Its closure must drain started work before returning, including
    /// cancellation and failure. Only this store releases and resumes its queue.
    @discardableResult
    func runExternalOperation(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        guard mayMutate else { return nil }
        operationActive = true
        return Task {
            await operation()
            operationActive = false
            finishDeferredQuit()
            await runQueue()?.value
        }
    }

    @discardableResult func refresh() -> Task<Void, Never>? {
        guard !isReading, !operationActive, !maintenancePresented, !quitPending else { return nil }
        isReading = true
        return Task {
            let refreshed = await loadLibrary()
            isReading = false
            finishDeferredQuit()
            // Confirmation may have queued work while this read was in flight.
            // runQueue preserves intentional pauses and all mutation gates.
            if refreshed { await runQueue()?.value }
        }
    }

    private func readAfterWriter() async throws -> BackendEvent {
        try await client.listAfterWriter { self.quitPending }
    }

    @discardableResult func loadLibrary() async -> Bool {
        do {
            let result = try await readAfterWriter()
            guard let list = result.items, let state = result.backendState else {
                throw BackendFailure(code: "protocol_error", message: "The wallpaper list is missing required fields.")
            }
            thumbnailGeneration = UUID()
            items = list; backendState = state; backupID = result.backupID
            if deletionUndo?.backupID != backupID { deletionUndo = nil }
            if confirmUndoID != backupID { confirmUndoID = nil }
            supportsActivation = result.capabilities?.activationV1 == true
            supportsResourceMaintenance = result.capabilities?.resourceMaintenanceV1 == true
            supportsCatalogUpgrade = result.capabilities?.catalogUpgradeV1 == true
            catalogCompatibility = result.catalogCompatibility ?? .unknown
            if !catalogCompatibility.permitsActivation && queue.pendingCount > 0 {
                queue.paused = true; failure = catalogCompatibility.failure
            } else if catalogCompatibility.permitsActivation && failure?.code == "catalog_incompatible" {
                failure = nil
            }
            reconcileReorderDraft()
            libraryRefreshFailure = nil; refreshDetailsExpanded = false
            return true
        } catch {
            catalogCompatibility = .unknown
            let value = backendFailure(error)
            backendState = ["recovery_required", "maintenance_required"].contains(value.code) ? value.code : "unavailable"
            libraryRefreshFailure = BackendFailure(code: "library_refresh_failed", message: value.message, backupID: value.backupID,
                                                   detail: value.detail, diagnostics: value.diagnostics,
                                                   detailKey: value.detailKey, detailArguments: value.detailArguments)
            if let id = value.backupID { backupID = id }
            if queue.pendingCount > 0 { queue.paused = true }
            logger.error("Library refresh failed: \(value.code, privacy: .public)")
            return false
        }
    }

    func beginDeletion(_ item: WallpaperItem) {
        guard mayMutate else { return }
        guard item.canDelete, item.selection == "not_selected" else {
            failure = BackendFailure(code: item.selection == "selected" ? "in_use" : "selection_unknown", message: "This wallpaper cannot be deleted at this time.",
                                     detail: item.selection == "selected" ? item.usageGuidance : nil)
            return
        }
        replacementReview = nil
        deleteCandidate = item
    }

    func beginRename(_ item: WallpaperItem) {
        guard mayMutate, item.canRename else { return }
        renameText = item.name
        renameCandidate = item
    }

    @discardableResult func confirmRename() -> Task<Void, Never>? {
        guard let item = renameCandidate, mayMutate, item.canRename else { return nil }
        let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            show(BackendFailure(code: "invalid_name", message: "The display name must not be empty."))
            return nil
        }
        operationActive = true; renameCandidate = nil
        return Task {
            do {
                let result = try await client.run(BackendArguments.rename(id: item.id, name: name), command: .rename)
                guard ["renamed", "unchanged"].contains(result.status ?? ""), result.assetID == item.id else {
                    throw BackendFailure(code: "protocol_error", message: "The rename operation did not return a valid item state.")
                }
                backupID = result.backupID
                notice = result.status == "unchanged" ? L10n.text("ui.notice.name_unchanged") : L10n.text("ui.notice.name_updated")
                recordCleanup(result)
            } catch { show(error) }
            await loadLibrary()
            operationActive = false
            finishDeferredQuit()
            runQueue()
        }
    }

    func requestQuitAfterCurrent() { beginDeferredQuit(cancelPendingJobs: true) }

    func beginDeferredQuit(cancelPendingJobs: Bool) {
        guard !quitPending else { return }
        deferredQuitResponded = false
        quitPending = true
        cancelAutomationAuthorization()
        if cancelPendingJobs { stopPending() }
        // Read-only helpers also own a completion barrier. Stop observing now,
        // then wait for their natural exit and drained terminal response.
        cancelAnalysis()
    }

    @discardableResult func prepareRestore() -> Task<Void, Never>? {
        guard canPrepareRestore, let id = backupID else { return nil }
        operationActive = true
        return Task {
            do {
                let result = try await client.run(BackendArguments.restore(id: id, dryRun: true), command: .restore)
                guard result.status == "planned", result.backupID == id else {
                    throw BackendFailure(code: "protocol_error", message: "The restore preflight did not confirm this backup.")
                }
                if !quitPending { restoreCandidate = id }
            } catch { show(error) }
            operationActive = false
            finishDeferredQuit()
        }
    }

    @discardableResult func confirmRestore() -> Task<Void, Never>? {
        guard canConfirmRestore, let id = restoreCandidate else { return nil }
        restoreCandidate = nil; operationActive = true; queue.paused = true
        return Task {
            do {
                let result = try await client.run(BackendArguments.restore(id: id, dryRun: false), command: .restore)
                guard result.status == "restored", (result.restoredID ?? result.backupID) == id else {
                    throw BackendFailure(code: "protocol_error", message: "The restore operation did not return a completed state.")
                }
                failure = nil
                notice = L10n.text("ui.notice.restored")
                recordCleanup(result)
            } catch { show(error) }
            await loadLibrary()
            operationActive = false
            finishDeferredQuit()
        }
    }

    /// Ownership confirmation is the only path out of a drifted receipt. It is
    /// offered solely for entries the helper marked, and never while another
    /// mutation, read, or review holds the library.
    func canConfirmOwnership(_ item: WallpaperItem) -> Bool {
        mayMutate && item.ownershipChanged && adoptCandidate == nil && items.contains { $0.id == item.id }
    }

    @discardableResult func prepareAdoption(_ item: WallpaperItem) -> Task<Void, Never>? {
        guard canConfirmOwnership(item) else { return nil }
        operationActive = true
        return Task {
            do {
                let plan = try await client.run(BackendArguments.adoptOwnership(id: item.id, dryRun: true), command: .adopt)
                guard plan.status == "planned", plan.assetID == item.id, plan.planToken?.isEmpty == false else {
                    throw BackendFailure(code: "protocol_error", message: "The ownership preview did not return a confirmation token.")
                }
                if !quitPending { adoptPlan = plan; adoptCandidate = item }
            } catch { show(error) }
            operationActive = false
            finishDeferredQuit()
        }
    }

    var adoptionConfirmationMessage: String {
        guard let item = adoptCandidate else { return "" }
        let recorded = adoptPlan?.ownershipRecorded.map { ManagedStorage.format($0.totalBytes) } ?? L10n.text("ui.common.size_unknown")
        let current = adoptPlan?.ownershipCurrent.map { ManagedStorage.format($0.totalBytes) } ?? L10n.text("ui.common.size_unknown")
        return L10n.format("ui.library.adopt_confirmation", item.name, recorded, current)
    }

    func cancelAdoption() { adoptCandidate = nil; adoptPlan = nil }

    @discardableResult func confirmAdoption() -> Task<Void, Never>? {
        guard let item = adoptCandidate, let token = adoptPlan?.planToken, !token.isEmpty, mayMutate else { return nil }
        adoptCandidate = nil; adoptPlan = nil; operationActive = true
        return Task {
            do {
                let result = try await client.run(BackendArguments.adoptOwnership(id: item.id, dryRun: false, planToken: token), command: .adopt)
                guard result.status == "adopted", result.assetID == item.id else {
                    throw BackendFailure(code: "protocol_error", message: "The ownership confirmation did not return a completed state.")
                }
                notice = L10n.text("ui.notice.ownership_confirmed")
            } catch { show(error) }
            await loadLibrary()
            operationActive = false
            finishDeferredQuit()
            runQueue()
        }
    }

    func cancelQuitAfterReorderFailure() {
        guard quitPending, !deferredQuitResponded else { return }
        deferredQuitResponded = true; quitPending = false
        cancelDeferredQuit()
    }

    func finishDeferredQuit() {
        if quitPending && !operationActive && !automationOperationIsActive() && !isPreparing && !isReading && !maintenanceBusy && analysisFlightID == nil && !deferredQuitResponded {
            deferredQuitResponded = true
            logger.info("Native wallpaper task ended; completing requested quit")
            completeDeferredQuit()
        }
    }

    func openSystemWallpaper() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }
    func openBackups() {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Phonto/backups")
        NSWorkspace.shared.open(url)
    }
    func dismissFailure() { failure = nil; failureDetailsExpanded = false }
    func show(_ error: Error) {
        let value = backendFailure(error); failure = value; failureDetailsExpanded = false
        // Paths, names and helper stderr stay in the local details disclosure.
        logger.error("Wallpaper operation failed: \(value.code, privacy: .public)")
        if let id = value.backupID { backupID = id }
        if value.pausesQueue { queue.paused = true }
        if value.code == "recovery_required" { backendState = "recovery_required"; queue.paused = true }
        if value.code == "maintenance_required" { backendState = "maintenance_required"; queue.paused = true }
        if value.code == "helper_missing" { backendState = "unavailable" }
    }
    func backendFailure(_ error: Error) -> BackendFailure {
        error as? BackendFailure ?? BackendFailure(code: "internal_error", message: error.localizedDescription)
    }
}
