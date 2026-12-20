import AppKit
import Observation
import PhontoCore

/// The overview reads saved presets. Each sheet owns one revision-pinned draft.
@MainActor @Observable
final class AutomationViewModel {
    typealias NextOccurrenceCalculator = AutomationNextPresentation.Calculator
    var document = AutomationDocument(presets: [], activePresetID: nil)
    var runtime: AutomationRuntime? {
        didSet {
            reconcileLocationFeedback()
            if runtime?.recentResults != oldValue?.recentResults ||
                (runtime?.alignment != oldValue?.alignment && runtime?.alignment?.phase.isTerminal == true) {
                requestLibraryRefresh()
            }
        }
    }
    var serviceState: AutomationServiceStatus = .notRegistered
    var launchPhase: AutomationLaunchPhase = .idle
    var failure: BackendFailure?
    var detailsExpanded = false
    var runtimeDetailsExpanded = false
    var notice: String?
    var busy = false {
        didSet { if !busy { operationDidFinish?() } }
    }
    var locationAuthorizationActive = false
    var locationSetupPhase: AutomationLocationSetupPhase = .idle
    let locationLocator: AutomationLocationFormModel
    @ObservationIgnored private var locationRequestID: UUID?
    var presetEditor: AutomationPresetDraft?
    var locationEditor: AutomationLocationDraft?
    var locationFormID = UUID()
    var hasUnsavedPresetChanges = false
    var hasUnsavedLocationChanges = false
    var hasPresentedEditor: Bool { presetEditor != nil || locationEditor != nil }
    var hasUnsavedChanges: Bool { hasUnsavedPresetChanges || hasUnsavedLocationChanges }
    var deletePresetCandidate: AutomationPreset?
    var loaded = false
    var agentUnavailable = false
    var agentRunning = false
    var libraryLocationWarning: String?
    var isRunning: Bool {
        document.globalEnabled && serviceState == .enabled && agentRunning &&
            !agentUnavailable && runtime?.failureMessage == nil && runtime?.resourceRecovery == nil
    }
    @ObservationIgnored private var persistedRevision: UInt64?
    @ObservationIgnored private let appURL: URL
    @ObservationIgnored private let statusIdentityCache = AutomationStatusIdentityCache()
    @ObservationIgnored let storage: AutomationStore
    @ObservationIgnored let service: any AutomationServiceManaging
    let canManageServices: Bool
    @ObservationIgnored let manualSelection: any AutomationManualSelectionManaging
    @ObservationIgnored let locationAuthorization: any AutomationLocationAuthorizationCoordinating
    @ObservationIgnored private var operationDidFinish: (@MainActor () -> Void)?
    @ObservationIgnored private var quitRequested: @MainActor () -> Bool = { false }
    @ObservationIgnored private var locationAuthorizationIntentID: UUID?
    @ObservationIgnored private let nextPresentation: AutomationNextPresentation
    @ObservationIgnored private let presentationNow: @Sendable () -> Date
    @ObservationIgnored private var pendingLibraryRefresh = false
    @ObservationIgnored private var libraryRefreshInFlight = false
    @ObservationIgnored private var libraryRefreshRequestID = UUID()
    @ObservationIgnored private var libraryRefreshFailures = 0
    @ObservationIgnored private var libraryRefreshRetryDeadline: TimeInterval?
    @ObservationIgnored private var failedLibraryGeneration: UUID?
    @ObservationIgnored private let libraryRefreshNow: @MainActor () -> TimeInterval
    @ObservationIgnored private var cachedLocationForm: (revision: UInt64, state: AutomationLocationEditorState)?

    init(directory: URL = AutomationStore.defaultDirectory, appURL: URL = Bundle.main.bundleURL,
         service: (any AutomationServiceManaging)? = nil,
         manualSelection: (any AutomationManualSelectionManaging)? = nil,
         locationAuthorization: (any AutomationLocationAuthorizationCoordinating)? = nil,
         locationProvider: (any AutomationLocationProviding)? = nil,
         nextOccurrence: NextOccurrenceCalculator? = nil,
         presentationNow: @escaping @Sendable () -> Date = Date.init,
         libraryRefreshNow: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        canManageServices = service != nil || AutomationInstallation.isInstalledManager
        let storage = AutomationStore(directory: directory)
        let service = service ?? AutomationService(rootURL: directory, appURL: appURL)
        let gate = manualSelection ?? AutomationManualSelectionGate(rootURL: directory)
        self.locationLocator = AutomationLocationFormModel(provider: locationProvider)
        self.appURL = appURL
        self.storage = storage; self.service = service; self.manualSelection = gate
        self.locationAuthorization = locationAuthorization ?? AutomationLocationAuthorizationCoordinator(
            storage: storage, appURL: appURL, service: service, manualSelection: gate)
        self.presentationNow = presentationNow
        self.libraryRefreshNow = libraryRefreshNow
        if let nextOccurrence {
            nextPresentation = AutomationNextPresentation(clock: presentationNow, calculator: nextOccurrence)
        } else { nextPresentation = AutomationNextPresentation(clock: presentationNow) }
        service.launchPhaseChanged = { [weak self] phase in self?.launchPhase = phase }
        self.locationAuthorization.phaseChanged = { [weak self] phase in self?.locationSetupPhase = phase }
    }

    func refresh() {
        defer { reconcileLocationFeedback() }
        guard !busy else { return }
        guard !hasPresentedEditor else { refreshStatus(); return }
        serviceState = service.status
        do {
            let saved = try storage.loadRules()
            document = saved ?? AutomationDocument(presets: [], activePresetID: nil)
            persistedRevision = saved?.revision
            runtime = try storage.loadRuntime()
            loaded = true
            try inspectAgent()
        } catch { loaded = false; report(error) }
    }

    func refreshStatus() {
        guard !busy else { return }
        defer { reconcileLocationFeedback(); _ = nextDescriptions() }
        serviceState = service.status
        do {
            runtime = try storage.loadRuntime()
            // An open draft must retain the revision it was created against.
            if !hasPresentedEditor, let saved = try storage.loadRules(), saved.revision != persistedRevision {
                document = saved; persistedRevision = saved.revision
            }
            try inspectAgent()
        } catch { report(error) }
    }

    func requestLibraryRefresh() {
        pendingLibraryRefresh = true
        libraryRefreshRequestID = UUID()
        resetLibraryRefreshBackoff()
    }

    private func resetLibraryRefreshBackoff() {
        libraryRefreshFailures = 0
        libraryRefreshRetryDeadline = nil
        failedLibraryGeneration = nil
    }

    /// A terminal result can arrive while an earlier list or import is running.
    /// Retain that refresh until the library accepts it, and coalesce later results.
    func refreshLibraryIfNeeded(_ library: AppStore) async {
        guard pendingLibraryRefresh, !libraryRefreshInFlight else { return }
        // A successful explicit refresh/repair has already satisfied the failed
        // read. A newer automation event clears this marker and still gets a read.
        if let failedLibraryGeneration, library.libraryRefreshFailure == nil,
           library.thumbnailGeneration != failedLibraryGeneration {
            pendingLibraryRefresh = false
            resetLibraryRefreshBackoff()
            return
        }
        if let deadline = libraryRefreshRetryDeadline, libraryRefreshNow() < deadline { return }
        guard let operation = library.refresh() else { return }
        let request = libraryRefreshRequestID
        libraryRefreshInFlight = true
        defer { libraryRefreshInFlight = false }
        pendingLibraryRefresh = false
        await operation.value
        if library.libraryRefreshFailure != nil {
            pendingLibraryRefresh = true
            // Do not delay an event that arrived while this older read drained.
            guard request == libraryRefreshRequestID else { return }
            let delays: [TimeInterval] = [2, 4, 8, 16, 30]
            let delay = delays[min(libraryRefreshFailures, delays.count - 1)]
            libraryRefreshFailures = min(libraryRefreshFailures + 1, delays.count)
            libraryRefreshRetryDeadline = libraryRefreshNow() + delay
            failedLibraryGeneration = library.thumbnailGeneration
        } else {
            resetLibraryRefreshBackoff()
        }
    }

    /// A service lifecycle operation has its own drain boundary and can overlap
    /// a library writer. Neither finishing first may complete a requested quit.
    func connectQuitLifecycle(to library: AppStore) {
        library.automationOperationIsActive = { [weak self] in self?.busy == true }
        library.cancelAutomationAuthorization = { [weak self] in self?.cancelLocationAuthorization() }
        operationDidFinish = { [weak library] in library?.finishDeferredQuit() }
        quitRequested = { [weak library] in library?.quitPending == true }
    }

    @discardableResult func setEnabled(_ enabled: Bool) -> Task<Void, Never>? {
        changeEnabled(enabled, requestAlignment: enabled)
    }

    private func changeEnabled(_ enabled: Bool, presetID: UUID? = nil,
                               requestAlignment: Bool = false, restart: Bool = false) -> Task<Void, Never>? {
        guard canManageServices, !busy, !quitRequested(), !hasPresentedEditor, !enabled || loaded else { return nil }
        busy = true; failure = nil; notice = nil
        return Task {
            defer { serviceState = service.status; busy = false }
            var startWasRequested = false
            do {
                if !enabled {
                    var settingsError: Error?
                    if loaded {
                        var updated = document; updated.globalEnabled = false; updated.alignmentRequest = nil
                        do { try save(updated) } catch { settingsError = error }
                    }
                    try await service.stopAndUnregister(timeout: .seconds(30))
                    document.globalEnabled = false
                    if let settingsError { report(settingsError) }
                    if settingsError != nil || !loaded { notice = L10n.text("automation.stopped_preserved") }
                    return
                }
                var updated = document
                if let presetID { updated.activePresetID = presetID }
                guard updated.activePreset != nil, !updated.rules.isEmpty else {
                    throw AutomationStoreError.invalidDocument(L10n.text("automation.status_choose_current"))
                }
                let needsStart = !document.globalEnabled || service.status != .enabled || restart || agentUnavailable
                if needsStart, service.status != .notRegistered && service.status != .notFound {
                    try await service.stopAndUnregister(timeout: .seconds(30))
                }
                updated.globalEnabled = true
                if requestAlignment { updated.requestAlignment(at: Date(), resumingResourcePause: true) }
                try save(updated)
                if needsStart {
                    startWasRequested = true
                    try await service.enable()
                }
                serviceState = service.status
                try inspectAgent()
            } catch {
                if enabled, startWasRequested {
                    // A failed start cannot claim that automatic switching runs.
                    // Keep the selected preset; a subsequent explicit enable
                    // creates a fresh request. Never hide a conflicting save.
                    if service.status != .enabled {
                        var disabled = document; disabled.globalEnabled = false; disabled.alignmentRequest = nil
                        do { try save(disabled) }
                        catch { report(error); return }
                    }
                }
                report(error)
            }
        }
    }

    func displayName(for preset: AutomationPreset) -> String {
        preset.id == AutomationDocument.defaultPresetID && preset.name == AutomationDocument.defaultPresetName
            ? L10n.text("automation.preset_default") : preset.name
    }

    /// The explicit control is the commit intent; no manual draft is created.
    @discardableResult
    func authorizeLocation(library: AppStore,
                           completion: ((AutomationLocationSetupOutcome) -> Void)? = nil) -> Task<Void, Never>? {
        guard loaded, !busy, !hasPresentedEditor, !quitRequested(),
              let token = locationLocator.beginAutomaticSetup() else { return nil }
        let intentID = UUID(), revision = persistedRevision, formID = locationFormID
        guard let operation = library.runExternalOperation({ [self] in
            var outcome: AutomationLocationSetupOutcome
            if locationAuthorizationIntentID == intentID, !Task.isCancelled, !library.quitPending {
                outcome = await locationAuthorization.authorize(expectedRevision: revision)
            } else { outcome = AutomationLocationSetupOutcome(cancelled: true) }
            if locationAuthorizationIntentID != intentID || Task.isCancelled || library.quitPending {
                outcome.cancelled = true
            }
            locationAuthorizationIntentID = nil
            let mayEnable = locationLocator.finishAutomaticSetup(outcome, token: token)
            if let error = outcome.failure { report(error) }
            if mayEnable {
                let fix = outcome.evidence?.usableFix == true ? outcome.evidence?.fix.flatMap {
                    AutomationLocationFormModel.isFresh($0) ? $0 : nil
                } : nil
                let location = fix.map { Self.savedLocation($0) } ?? document.location
                do { try commitLocation(automatic: true, location: location, expectedRevision: revision) }
                catch { report(error) }
            }
            if !library.quitPending, locationFormID == formID { completion?(outcome) }
            locationAuthorizationActive = false
            serviceState = service.status
            do { runtime = try storage.loadRuntime(); try inspectAgent() }
            catch {
                if let original = failure {
                    report(BackendFailure(code: original.code,
                        message: original.message + "\nStatus refresh also failed: " + error.localizedDescription,
                        backupID: original.backupID, detail: original.detail, diagnostics: original.diagnostics,
                        detailKey: original.detailKey, detailArguments: original.detailArguments))
                } else { report(error) }
            }
            reconcileLocationFeedback()
            busy = false
        }) else {
            _ = locationLocator.finishAutomaticSetup(AutomationLocationSetupOutcome(cancelled: true), token: token)
            report(BackendFailure(code: "automation_blocked", message: "Finish the current operation before allowing location."))
            return nil
        }
        busy = true; locationAuthorizationActive = true
        locationAuthorizationIntentID = intentID
        failure = nil; notice = nil
        return operation
    }

    @discardableResult func locate() -> Task<Void, Never>? {
        guard loaded, !busy, !hasPresentedEditor, !quitRequested() else { return nil }
        let identifier = UUID(), revision = persistedRevision
        locationRequestID = identifier; busy = true; failure = nil; notice = nil
        return Task { [self] in
            defer { locationRequestID = nil; reconcileLocationFeedback(); busy = false }
            guard locationRequestID == identifier, !Task.isCancelled, !quitRequested() else { return }
            let fix = await locationLocator.acquireLocation()
            guard locationRequestID == identifier, !Task.isCancelled, !quitRequested(), let fix else { return }
            do { try commitLocation(automatic: document.autoUpdateLocation,
                                    location: Self.savedLocation(fix), expectedRevision: revision) }
            catch { report(error) }
        }
    }

    func disableAutomaticLocation() {
        guard loaded, !busy, !hasPresentedEditor, !quitRequested(), document.autoUpdateLocation else { return }
        do { try commitLocation(automatic: false, location: resolvedLocationSnapshot ?? document.location,
                                expectedRevision: persistedRevision) }
        catch { report(error) }
    }

    func cancelLocationAuthorization() {
        locationAuthorizationIntentID = nil; locationRequestID = nil
        locationLocator.cancel()
        locationAuthorization.cancel()
    }

    private static func savedLocation(_ fix: AutomationLocationFix) -> AutomationLocation {
        AutomationLocation(latitude: fix.latitude, longitude: fix.longitude,
            timeZoneIdentifier: fix.systemTimeZoneID, capturedAt: fix.timestamp, source: .oneTime)
    }

    private func reconcileLocationFeedback() {
        locationLocator.receiveAutomaticState(runtime?.locationState, savedLocation: document.location,
            backgroundExpected: AutomationLocationPolicy.needsAutomaticLocation(document), now: presentationNow())
    }

    private func commitLocation(automatic: Bool, location: AutomationLocation?, expectedRevision: UInt64?) throws {
        guard persistedRevision == expectedRevision else { throw AutomationStoreError.revisionConflict }
        var updated = document
        updated.autoUpdateLocation = automatic; updated.location = location
        guard updated.autoUpdateLocation != document.autoUpdateLocation || updated.location != document.location else {
            guard try storage.loadRules() == document else { throw AutomationStoreError.revisionConflict }
            return
        }
        let instant = presentationNow()
        let before = AutomationLocationPolicy.resolvedLocation(document: document, state: runtime?.locationState,
            now: instant, timeZone: .current)
        let after = AutomationLocationPolicy.resolvedLocation(document: updated, state: runtime?.locationState,
            now: instant, timeZone: .current)
        if (automatic != document.autoUpdateLocation || !Self.samePosition(before, after)),
           updated.globalEnabled, updated.rules.contains(where: { $0.trigger.isSolar }) {
            updated.requestAlignment(at: instant)
        }
        document = try storage.saveRules(updated, expectedRevision: expectedRevision)
        persistedRevision = document.revision
        if !automatic { locationLocator.clearSetupFeedback() }
        failure = nil; notice = nil
        reconcileLocationFeedback()
    }

    var locationSetupDescription: String {
        switch locationSetupPhase {
        case .pausing: L10n.text("automation.service_stopping")
        case .authorizing, .idle: L10n.text("automation.location_authorizing")
        case .finishing: L10n.text("automation.location_finishing")
        case .resuming:
            L10n.text(launchPhase == .recovering ? "automation.status_recovering" : "automation.status_starting")
        }
    }

    func dismissPresetEditor() {
        presetEditor = nil; hasUnsavedPresetChanges = false
    }

    func dismissLocationEditor() {
        cancelLocationAuthorization()
        cachedLocationForm?.state.locator.cancel()
        locationEditor = nil; hasUnsavedLocationChanges = false
        cachedLocationForm = nil; locationFormID = UUID()
    }

    func dismissEditor() {
        dismissPresetEditor()
        dismissLocationEditor()
    }

    var offersBackgroundRetry: Bool {
        loaded && document.globalEnabled && serviceState == .enabled && agentUnavailable
    }

    @discardableResult func retryBackgroundService() -> Task<Void, Never>? {
        guard offersBackgroundRetry, !busy else { return nil }
        return changeEnabled(true, restart: true)
    }

    @discardableResult func setCurrentPreset(_ preset: AutomationPreset, in library: AppStore) -> Task<Void, Never>? {
        guard !busy, !document.globalEnabled || preset.id != document.activePresetID,
              let saved = document.presets.first(where: { $0.id == preset.id }),
              library.mayMutate, library.supportsActivation,
              enableBlocker(library: library, preset: saved) == nil else { return nil }
        return changeEnabled(true, presetID: preset.id, requestAlignment: true)
    }

    /// Retain the inline form across page/window changes, including invalid raw
    /// input. Merely reading the form never starts location or saves settings.
    var locationFormState: AutomationLocationEditorState {
        if let cachedLocationForm, cachedLocationForm.revision == document.revision || locationEditor != nil {
            return cachedLocationForm.state
        }
        let draft = AutomationLocationDraft(autoUpdateLocation: document.autoUpdateLocation,
            location: document.location, baseRevision: persistedRevision)
        let state = AutomationLocationEditorState(draft: draft,
            locator: locationLocator)
        cachedLocationForm = (document.revision, state)
        return state
    }

    @discardableResult func beginLocationEditing(_ draft: AutomationLocationDraft) -> Bool {
        guard loaded, !busy, presetEditor == nil, !quitRequested(), draft.baseRevision == persistedRevision else { return false }
        if let locationEditor { return locationEditor.id == draft.id && locationEditor.baseRevision == draft.baseRevision }
        failure = nil; locationEditor = draft
        return true
    }

    func saveLocationDraft(_ draft: AutomationLocationDraft) {
        guard loaded, !busy, !quitRequested(), locationEditor?.id == draft.id,
              locationEditor?.baseRevision == draft.baseRevision else { return }
        guard draft.isValid else {
            report(AutomationStoreError.invalidDocument(L10n.text("automation.location_invalid"))); return
        }
        do {
            try commitLocation(automatic: draft.autoUpdateLocation, location: draft.location,
                               expectedRevision: draft.baseRevision)
            dismissLocationEditor(); failure = nil; notice = nil
        } catch { report(error) }
    }

    func beginPresetCreation() {
        guard loaded, !busy, !hasPresentedEditor, !quitRequested(), allowAnotherPreset() else { return }
        failure = nil
        presetEditor = AutomationPresetDraft(mode: .create, baseRevision: persistedRevision)
    }

    func beginPresetEditing(_ preset: AutomationPreset) {
        guard loaded, !busy, !hasPresentedEditor, !quitRequested() else { return }
        failure = nil
        presetEditor = AutomationPresetDraft(id: preset.id, name: displayName(for: preset), mode: .edit,
            rules: preset.rules.map { AutomationRuleDraft(rule: $0) },
            baseRevision: persistedRevision)
    }

    @discardableResult func savePresetDraft(_ draft: AutomationPresetDraft) -> Task<Void, Never>? {
        guard loaded, !busy, !quitRequested(), presetEditor?.editorSessionID == draft.editorSessionID,
              presetEditor?.baseRevision == draft.baseRevision else { return nil }
        guard draft.isValid else {
            report(AutomationStoreError.invalidDocument(L10n.text("automation.complete_preset"))); return nil
        }
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !document.presets.contains(where: {
            $0.id != (draft.mode == .edit ? draft.id : nil)
                && displayName(for: $0).localizedCaseInsensitiveCompare(name) == .orderedSame
        }) else { report(AutomationStoreError.invalidDocument(L10n.text("automation.preset_duplicate_name"))); return nil }
        let wasEnabled = document.globalEnabled
        var updated = document
        let preset = AutomationPreset(id: draft.id, name: name, rules: draft.rules.compactMap(\.rule))
        if draft.mode == .edit {
            guard let index = updated.presets.firstIndex(where: { $0.id == draft.id }) else {
                report(AutomationStoreError.revisionConflict); return nil
            }
            updated.presets[index] = preset
        } else { updated.presets.append(preset) }
        if updated.activePresetID == preset.id, preset.rules.isEmpty {
            updated.globalEnabled = false; updated.alignmentRequest = nil
        } else if updated.globalEnabled, updated.activePresetID == preset.id,
           let old = document.activePreset, !Self.sameScheduling(old.rules, preset.rules) {
            updated.requestAlignment(at: Date())
        }
        do {
            document = try storage.saveRules(updated, expectedRevision: draft.baseRevision)
            persistedRevision = document.revision
            dismissPresetEditor(); failure = nil; notice = nil
            if wasEnabled, !document.globalEnabled { return stopAfterRulesRemoved() }
        } catch { report(error) }
        return nil
    }

    @discardableResult func deletePreset(_ preset: AutomationPreset) -> Task<Void, Never>? {
        guard loaded, !busy, !hasPresentedEditor, !quitRequested() else { return nil }
        let wasEnabled = document.globalEnabled
        var updated = document
        updated.presets.removeAll { $0.id == preset.id }
        if updated.activePresetID == preset.id {
            updated.activePresetID = nil; updated.globalEnabled = false; updated.alignmentRequest = nil
        }
        do {
            try save(updated); deletePresetCandidate = nil
            if wasEnabled, !document.globalEnabled { return stopAfterRulesRemoved() }
        } catch { report(error) }
        return nil
    }

    private func stopAfterRulesRemoved() -> Task<Void, Never> {
        busy = true
        return Task {
            do { try await service.stopAndUnregister(timeout: .seconds(30)) }
            catch { report(error) }
            serviceState = service.status; busy = false
        }
    }

    private static func sameScheduling(_ lhs: [AutomationRule], _ rhs: [AutomationRule]) -> Bool {
        return lhs.count == rhs.count && zip(lhs, rhs).allSatisfy {
            $0.id == $1.id && $0.trigger == $1.trigger && $0.targetID.uppercased() == $1.targetID.uppercased()
        }
    }

    private static func samePosition(_ lhs: AutomationLocation?, _ rhs: AutomationLocation?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): true
        case let (left?, right?):
            left.latitude == right.latitude && left.longitude == right.longitude &&
                left.timeZoneIdentifier == right.timeZoneIdentifier
        default: false
        }
    }

    var currentAlignment: AutomationAlignmentState? {
        guard document.globalEnabled, let request = document.alignmentRequest,
              let state = runtime?.alignment, state.requestID == request.id,
              state.presetID == document.activePresetID else { return nil }
        return state
    }

    var alignmentDescription: String? {
        guard runtime?.resourceRecovery == nil else { return nil }
        guard document.globalEnabled, document.alignmentRequest != nil else { return nil }
        guard let state = currentAlignment else { return L10n.text("automation.alignment_requested") }
        switch state.phase {
        case .requested, .applying: return L10n.text("automation.alignment_applying")
        case .waiting:
            return L10n.text(state.waitingReason == .location ? "automation.alignment_location" :
                state.waitingReason == .busy ? "automation.alignment_busy" : "automation.alignment_condition")
        case .applied, .unchanged: return nil
        case .failed: return L10n.text("automation.alignment_failed")
        case .uncertain: return L10n.text("automation.alignment_uncertain")
        }
    }

    var offersAlignmentRetry: Bool { runtime?.resourceRecovery == nil && currentAlignment?.phase == .failed }

    @discardableResult func resumeResourceRecovery() -> Task<Void, Never>? {
        guard document.globalEnabled, runtime?.resourceRecovery?.phase == .paused else { return nil }
        return changeEnabled(true, requestAlignment: true)
    }

    func retryAlignment() {
        guard offersAlignmentRetry, !busy, !quitRequested(), !hasPresentedEditor else { return }
        var updated = document; updated.requestAlignment(at: Date(), resumingResourcePause: true)
        do { try save(updated) } catch { report(error) }
    }

    /// The overview captures one clock instant for every row. Preserve the
    /// scheduler's global tie winner and consumed solar/location semantics.
    func nextDescriptions(now: Date? = nil, timeZone: TimeZone = .current) -> [UUID: String] {
        guard isRunning, document.activePresetID != nil else {
            nextPresentation.reset()
            return [:]
        }
        let request = AutomationNextRequest(document: document, now: now ?? presentationNow(), timeZone: timeZone,
            locationState: runtime?.locationState, consumedSolarIDs: Set(runtime?.consumedSolarIDs ?? []))
        var descriptions: [UUID: String] = [:]
        for rule in document.rules {
            if case .appearance = rule.trigger { descriptions[rule.id] = L10n.text("automation.next_appearance") }
        }
        if let next = nextPresentation.occurrence(for: request) {
            descriptions[next.ruleID] = L10n.format("automation.next_short", next.scheduledAt.formatted(
                Date.FormatStyle(date: .abbreviated, time: .shortened, locale: AppLanguage.current.locale,
                                 timeZone: timeZone)))
        }
        return descriptions
    }

    #if DEBUG
    func waitForNextDescriptions() async { await nextPresentation.waitUntilIdle() }
    #endif

    private var locationResolution: AutomationLocationResolution? {
        AutomationLocationPolicy.resolution(document: document, state: runtime?.locationState,
                                            now: Date(), timeZone: .current)
    }

    var resolvedLocationSnapshot: AutomationLocation? {
        guard let resolution = locationResolution else { return nil }
        var value = resolution.location
        if resolution.source == .automatic || resolution.source == .cached {
            value.source = .oneTime
            value.capturedAt = runtime?.locationState.fix?.timestamp
        }
        return value
    }

    var locationSourceDescription: String? {
        guard let resolution = locationResolution else { return nil }
        return switch resolution.source {
        case .automatic: L10n.text("automation.location_automatic")
        case .cached: L10n.text("automation.location_cached")
        case .saved: L10n.text(document.location?.source == .oneTime
            ? "automation.location_source_one_time" : "automation.saved_location")
        case .fallback: L10n.text("automation.location_fallback")
        }
    }

    func enableBlocker(library: AppStore, preset: AutomationPreset? = nil) -> String? {
        guard library.catalogCompatibility.permitsActivation else { return library.catalogCompatibility.userMessage }
        guard let active = preset ?? document.activePreset else { return L10n.text("automation.status_choose_current") }
        guard !active.rules.isEmpty else { return L10n.text("automation.preset_no_rules") }
        guard active.rules.contains(where: { rule in
            library.items.contains { $0.id == rule.targetID && $0.isAvailableAsAutomationTarget }
        }) else { return L10n.text("automation.target_invalid") }
        return nil
    }

    var waitingForLocation: Bool {
        return !document.rules.isEmpty && document.rules.allSatisfy { $0.trigger.isSolar }
            && locationResolution == nil
    }

    private func allowAnotherPreset() -> Bool {
        guard document.presets.count < 32 else {
            report(AutomationStoreError.invalidDocument(L10n.text("automation.preset_limit"))); return false
        }
        return true
    }

    private func save(_ updated: AutomationDocument) throws {
        document = try storage.saveRules(updated, expectedRevision: persistedRevision)
        persistedRevision = document.revision; failure = nil
        reconcileLocationFeedback()
    }

    private func inspectAgent() throws {
        guard document.globalEnabled, serviceState == .enabled else {
            agentUnavailable = false; agentRunning = false; return
        }
        do {
            var running = false
            let control = AutomationControl(rootURL: storage.directory)
            if try control.session() != nil {
                let identity = try statusIdentityCache.identity(for: appURL)
                running = try control.verifiedRunningSession(expectedInstallation: identity) != nil
            }
            // Publish only the verified result, avoiding a false/true cycle on
            // every successful status poll while the helper is still running.
            agentRunning = running
            agentUnavailable = !running && Date().timeIntervalSince(document.activatedAt) > 5
        } catch {
            statusIdentityCache.invalidate()
            agentRunning = false
            agentUnavailable = true
            throw error
        }
    }

    private func report(_ error: Error) {
        failure = error as? BackendFailure ?? BackendFailure(code: "automation_error", message: error.localizedDescription)
        detailsExpanded = false
    }
}
