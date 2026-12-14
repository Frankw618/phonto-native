import SwiftUI
import Observation
import PhontoCore

/// Only manually entered coordinates are a draft. Acquisition state belongs to
/// the overview and survives this editor's recreation after a committed change.
@MainActor @Observable
final class AutomationLocationEditorState {
    var draft: AutomationLocationDraft
    let initialDraft: AutomationLocationDraft
    let locator: AutomationLocationFormModel
    var latitudeText: String
    var longitudeText: String
    var manualTouched = false
    var editingStarted = false
    private var manualModeSelected = false
    var automaticSetupAttempted: Bool { locator.automaticSetupAttempted }

    init(draft: AutomationLocationDraft, locator: AutomationLocationFormModel) {
        self.draft = draft; self.initialDraft = draft; self.locator = locator
        latitudeText = draft.location.map { String($0.latitude) } ?? ""
        longitudeText = draft.location.map { String($0.longitude) } ?? ""
    }

    var isDirty: Bool {
        draft.autoUpdateLocation != initialDraft.autoUpdateLocation ||
            latitudeText != (initialDraft.location.map { String($0.latitude) } ?? "") ||
            longitudeText != (initialDraft.location.map { String($0.longitude) } ?? "")
    }
    private var automaticFeedbackIsRelevant: Bool {
        !manualModeSelected && (draft.autoUpdateLocation || locator.automaticBusy || automaticSetupAttempted)
    }
    var needsAutomaticSetup: Bool {
        automaticFeedbackIsRelevant && !locator.automaticBusy && locator.automaticSetupRequired
    }
    var displayedAutomaticError: String? { automaticFeedbackIsRelevant ? locator.automaticError : nil }
    var showsLocationSettings: Bool {
        locator.authorizationDenied || (automaticFeedbackIsRelevant && locator.automaticAuthorizationDenied)
    }
    func beginAutomaticSetup() -> UUID? { locator.beginAutomaticSetup() }
    func useManualLocation() { draft.autoUpdateLocation = false; manualModeSelected = true }
    func beginManualEditing(location: AutomationLocation?) {
        if let location {
            draft.location = location
            latitudeText = String(location.latitude); longitudeText = String(location.longitude)
        }
        useManualLocation(); editingStarted = true
    }

    var manualCoordinates: (latitude: Double, longitude: Double)? {
        guard let latitude = Double(latitudeText), let longitude = Double(longitudeText),
              latitude.isFinite, longitude.isFinite, (-90...90).contains(latitude),
              (-180...180).contains(longitude) else { return nil }
        return (latitude, longitude)
    }

    func manualDraft(now: Date = Date()) -> AutomationLocationDraft? {
        guard let coordinates = manualCoordinates else { return nil }
        var value = draft
        value.autoUpdateLocation = false
        value.location = AutomationLocation(latitude: coordinates.latitude, longitude: coordinates.longitude,
            timeZoneIdentifier: TimeZone.current.identifier, capturedAt: now, source: .manual)
        return value
    }
}

struct AutomationLocationEditor: View {
    @Bindable private var state: AutomationLocationEditorState
    @State private var detailsExpanded = false
    let failure: BackendFailure?
    let busy: Bool
    let isEditing: Bool
    let authorizationBusy: Bool
    let authorizationDescription: String?
    let locationState: AutomationLocationState?
    let backgroundExpected: Bool
    let liveLocation: AutomationLocation?
    let liveLocationSource: String?
    let beginEditing: (AutomationLocationDraft) -> Bool
    let save: (AutomationLocationDraft) -> Void
    let cancel: () -> Void
    let dirtyChanged: (Bool) -> Void
    let setAutomatic: (Bool) -> Void
    let locate: () -> Void
    let retrySetup: () -> Void
    let cancelRequest: () -> Void

    init(state: AutomationLocationEditorState, failure: BackendFailure? = nil,
         busy: Bool = false, isEditing: Bool = false,
         authorizationBusy: Bool = false, authorizationDescription: String? = nil,
         liveLocation: AutomationLocation? = nil, liveLocationSource: String? = nil,
         locationState: AutomationLocationState? = nil, backgroundExpected: Bool = false,
         beginEditing: @escaping (AutomationLocationDraft) -> Bool = { _ in true },
         save: @escaping (AutomationLocationDraft) -> Void, cancel: @escaping () -> Void,
         dirtyChanged: @escaping (Bool) -> Void = { _ in },
         setAutomatic: @escaping (Bool) -> Void = { _ in }, locate: @escaping () -> Void = {},
         retrySetup: @escaping () -> Void = {}, cancelRequest: @escaping () -> Void = {}) {
        self.state = state; self.failure = failure; self.busy = busy; self.isEditing = isEditing
        self.authorizationBusy = authorizationBusy; self.authorizationDescription = authorizationDescription
        self.locationState = locationState; self.backgroundExpected = backgroundExpected
        self.liveLocation = liveLocation; self.liveLocationSource = liveLocationSource
        self.beginEditing = beginEditing; self.save = save; self.cancel = cancel; self.dirtyChanged = dirtyChanged
        self.setAutomatic = setAutomatic; self.locate = locate; self.retrySetup = retrySetup; self.cancelRequest = cancelRequest
    }

    private var showsManualEditor: Bool { isEditing || state.editingStarted }
    private var operationBusy: Bool { busy || state.locator.busy || state.locator.automaticBusy }
    private var displayedLocation: AutomationLocation? {
        showsManualEditor ? state.draft.location : (liveLocation ?? state.draft.location)
    }
    private var locationIssue: AutomationLocationFormModel.SnapshotIssue? {
        AutomationLocationFormModel.snapshotIssue(displayedLocation, automatic: state.draft.autoUpdateLocation)
    }
    private var metadata: String {
        let zone = TimeZone.current.localizedName(for: .generic, locale: AppLanguage.current.locale) ?? TimeZone.current.identifier
        guard let location = displayedLocation else { return L10n.text("automation.location_unset") + " · " + zone }
        let coordinates = String(format: "%.2f°, %.2f°", locale: AppLanguage.current.locale, location.latitude, location.longitude)
        let source = !showsManualEditor && liveLocation != nil ? (liveLocationSource ?? locationSource(location)) : locationSource(location)
        let captured = location.capturedAt.map { $0.formatted(Date.FormatStyle(
            date: .abbreviated, time: .shortened, locale: AppLanguage.current.locale, timeZone: .current)) }
        return L10n.format("automation.location_overview", coordinates, [source, zone, captured].compactMap { $0 }.joined(separator: " · "))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            controls
            Label(metadata, systemImage: locationIssue == nil ? "location" : "location.slash")
                .font(.caption).foregroundStyle(locationIssue == .expired || locationIssue == .timeZoneChanged ? Color.orange : Color.secondary)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if state.locator.busy || state.locator.automaticBusy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(state.locator.automaticBusy ? (authorizationDescription ?? L10n.text("automation.location_authorizing"))
                         : L10n.text("automation.location_locating"))
                        .font(.caption).foregroundStyle(.secondary)
                    Button(L10n.text("automation.location_cancel_request"), action: cancelRequest).controlSize(.small)
                }
            }
            if showsManualEditor, let failure { ErrorBanner(error: failure, isExpanded: $detailsExpanded) }
            if locationIssue == .timeZoneChanged {
                Text(L10n.text("automation.location_timezone_changed")).font(.caption).foregroundStyle(.orange)
            } else if locationIssue == .expired {
                Text(L10n.text("automation.location_stale")).font(.caption).foregroundStyle(.orange)
            }
            if let error = state.locator.error { Text(error).font(.caption).foregroundStyle(.orange) }
            if let error = state.displayedAutomaticError, error != state.locator.error {
                Text(error).font(.caption).foregroundStyle(.orange)
            }
            if state.showsLocationSettings {
                Button(L10n.text("automation.location_open_settings")) { state.locator.openSettings() }.controlSize(.small)
            }
            if state.draft.autoUpdateLocation, !backgroundExpected, !operationBusy, !showsManualEditor {
                Text(L10n.text("automation.location_updates_when_needed")).font(.caption).foregroundStyle(.secondary)
            }
            if showsManualEditor { manualCoordinates }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: state.isDirty, initial: true) { _, dirty in dirtyChanged(showsManualEditor && dirty) }
        .onChange(of: locationState, initial: true) { _, value in
            state.locator.receiveAutomaticState(value, savedLocation: state.initialDraft.location, backgroundExpected: backgroundExpected)
        }
    }

    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { automaticToggle; locateButton; manualButton; if state.needsAutomaticSetup { setupButton }; Spacer(minLength: 0) }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) { automaticToggle; locateButton; Spacer(minLength: 0) }
                HStack(spacing: 12) { manualButton; if state.needsAutomaticSetup { setupButton }; Spacer(minLength: 0) }
            }
        }.controlSize(.small)
    }
    private var automaticToggle: some View {
        Toggle(L10n.text("automation.location_auto_update"), isOn: Binding(
            get: { state.draft.autoUpdateLocation }, set: { setAutomatic($0) }))
            .toggleStyle(.checkbox).fixedSize().help(L10n.text("automation.location_shared_help"))
            .disabled(operationBusy || showsManualEditor).accessibilityIdentifier("location.automatic")
    }
    private var locateButton: some View {
        Button(L10n.text(state.locator.error != nil || (state.displayedAutomaticError != nil && !state.needsAutomaticSetup)
            ? "automation.location_retry" : "automation.use_location"), action: locate)
            .fixedSize().disabled(operationBusy || showsManualEditor).accessibilityIdentifier("location.locate")
    }
    private var setupButton: some View {
        Button(L10n.text("automation.location_setup_retry"), action: retrySetup)
            .fixedSize().disabled(operationBusy || showsManualEditor)
    }
    private var manualButton: some View {
        Button(L10n.text("automation.location_enter_manually")) {
            guard beginEditing(state.draft) else { return }
            state.beginManualEditing(location: displayedLocation)
        }.fixedSize().disabled(operationBusy || showsManualEditor).accessibilityIdentifier("location.manual")
    }
    private var manualCoordinates: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.text("automation.location_manual_help")).font(.caption).foregroundStyle(.secondary)
            Form {
                TextField(L10n.text("automation.latitude"), text: Binding(get: { state.latitudeText }, set: { value in
                    guard !operationBusy, value != state.latitudeText else { return }
                    state.latitudeText = value; state.manualTouched = true
                }))
                TextField(L10n.text("automation.longitude"), text: Binding(get: { state.longitudeText }, set: { value in
                    guard !operationBusy, value != state.longitudeText else { return }
                    state.longitudeText = value; state.manualTouched = true
                }))
            }.formStyle(.columns).textFieldStyle(.roundedBorder).controlSize(.small).disabled(operationBusy)
            if state.manualTouched, state.manualCoordinates == nil {
                Text(L10n.text("automation.location_invalid_coordinates")).font(.caption).foregroundStyle(.orange)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(L10n.text("ui.common.cancel"), action: cancel).keyboardShortcut(.cancelAction)
                Button(L10n.text("automation.save")) { if let draft = state.manualDraft() { save(draft) } }
                    .keyboardShortcut(.defaultAction).disabled(!state.isDirty || state.manualCoordinates == nil)
                    .accessibilityIdentifier("location.save")
            }.controlSize(.small).disabled(operationBusy)
        }
    }
    private func locationSource(_ location: AutomationLocation) -> String {
        switch location.source {
        case .manual: L10n.text("automation.location_source_manual")
        case .oneTime: L10n.text("automation.location_source_one_time")
        case nil: L10n.text("automation.saved_location")
        }
    }
}
