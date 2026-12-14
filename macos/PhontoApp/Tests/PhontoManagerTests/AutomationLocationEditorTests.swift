import AppKit
import SwiftUI
import Testing
import PhontoCore
@testable import PhontoManager

@MainActor private final class LocationEditorProvider: AutomationLocationProviding {
    var authorization: AutomationLocationAuthorization = .notDetermined
    var requests = 0
    var result: AutomationLocationUpdate = .unavailable("The layout fixture has no location service.")
    func request(allowAuthorizationPrompt: Bool) async -> AutomationLocationUpdate {
        requests += 1
        return result
    }
    func cancel() {}
}

/// Run once per PHONTO_TEST_LANGUAGE process, as with the other native layout tests.
@Test(arguments: ["empty", "automatic", "denied", "failure"])
@MainActor func inlineGlobalLocationControlsFitNativeWidthsWithoutStartingAnEdit(state: String) throws {
    LayoutTestSupport.prepareApplication()
    for size in [CGSize(width: 360, height: 360), CGSize(width: 720, height: 300)] {
        let provider = LocationEditorProvider()
        if state == "denied" { provider.authorization = .denied }
        let status: AutomationLocationStatus = state == "automatic" ? .ready : state == "failure" ? .failed : .idle
        let locationState = AutomationLocationState(status: status)
        let locator = AutomationLocationFormModel(provider: provider, initialState: locationState)
        let location = AutomationLocation(latitude: 1.25, longitude: 2.5,
            timeZoneIdentifier: TimeZone.current.identifier, capturedAt: Date(), source: .oneTime)
        let draft = AutomationLocationDraft(autoUpdateLocation: state == "automatic",
            location: state == "denied" ? location : nil, baseRevision: 7)
        var saves = 0, authorizations = 0, editingRequests = 0, dirty = false
        let failure = state == "failure"
            ? BackendFailure(code: "automation_blocked", message: "Synthetic location setup failure. Saved settings are unchanged.")
            : nil
        let editorState = AutomationLocationEditorState(draft: draft, locator: locator)
        let (host, window) = LayoutTestSupport.mount(AutomationLocationEditor(state: editorState,
            failure: failure, isEditing: state == "failure",
            liveLocation: state == "automatic" ? location : nil,
            liveLocationSource: state == "automatic" ? L10n.text("automation.location_automatic") : nil,
            locationState: locationState, beginEditing: { _ in editingRequests += 1; return true },
            save: { _ in saves += 1 }, cancel: {},
            dirtyChanged: { dirty = $0 }, retrySetup: { authorizations += 1 })
            .environment(\.locale, AppLanguage.current.locale), size: size)
        defer { LayoutTestSupport.unmount(window) }
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.width <= size.width + 1 && host.fittingSize.height <= size.height + 1)
        #expect(provider.requests == 0 && authorizations == 0 && editingRequests == 0 && saves == 0 && !dirty)
        if state == "empty" || state == "automatic" { #expect(host.fittingSize.height <= 100) }
        #expect(locator.manualEntryAllowed)
        try LayoutTestSupport.snapshot(host, name: "automation-location-inline-\(state)-\(Int(size.width))")
    }
}

@MainActor private func locationEditorTextFields(in view: NSView) -> [NSTextField] {
    if let field = view as? NSTextField, field.isEditable { return [field] }
    return view.subviews.flatMap { locationEditorTextFields(in: $0) }
}

@Test(.timeLimit(.minutes(1))) @MainActor
func focusingUnchangedFallbackCoordinatesPreservesSavedLocationEvidence() async throws {
    LayoutTestSupport.prepareApplication()
    let provider = LocationEditorProvider(); provider.authorization = .unavailable
    let state = AutomationLocationState(status: .unavailable)
    let locator = AutomationLocationFormModel(provider: provider, initialState: state)
    let location = AutomationLocation(latitude: 1.25, longitude: 2.5,
        timeZoneIdentifier: TimeZone.current.identifier,
        capturedAt: Date().addingTimeInterval(-7200), source: .oneTime)
    let draft = AutomationLocationDraft(autoUpdateLocation: true, location: location, baseRevision: 7)
    var dirtyEvents: [Bool] = [], editingRequests = 0
    let editorState = AutomationLocationEditorState(draft: draft, locator: locator)
    editorState.editingStarted = true
    let (host, window) = LayoutTestSupport.mount(AutomationLocationEditor(state: editorState,
        locationState: state,
        beginEditing: { _ in editingRequests += 1; return true }, save: { _ in }, cancel: {},
        dirtyChanged: { dirtyEvents.append($0) })
        .environment(\.locale, AppLanguage.current.locale), size: CGSize(width: 620, height: 360))
    defer { LayoutTestSupport.unmount(window) }
    for _ in 0..<3 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
    let fields = locationEditorTextFields(in: host)
    let latitude = try #require(fields.first { $0.stringValue == "1.25" })
    let longitude = try #require(fields.first { $0.stringValue == "2.5" })
    for field in [latitude, longitude] {
        #expect(window.makeFirstResponder(field))
        let delegate = try #require(field.delegate)
        // Native focus/refresh can report the existing value to the binding.
        // It is not a user edit and must not turn one-time evidence into Manual.
        delegate.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
    }
    #expect(!dirtyEvents.contains(true))
    #expect(editingRequests == 0)
    #expect(provider.requests == 0 && locator.manualEntryAllowed)
    // A real coordinate edit through the same native delegate must still reach
    // the draft, proving the unchanged-value check exercised a live binding.
    #expect(window.makeFirstResponder(latitude))
    latitude.stringValue = "1.5"
    latitude.currentEditor()?.string = "1.5"
    let delegate = try #require(latitude.delegate)
    delegate.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: latitude))
    for _ in 0..<3 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
    #expect(dirtyEvents.contains(true))
    #expect(editingRequests == 0)
}

@Test(.timeLimit(.minutes(1))) @MainActor
func inlineLocationDraftKeepsInvalidInputAcrossNativeRemount() async throws {
    LayoutTestSupport.prepareApplication()
    let provider = LocationEditorProvider(); provider.authorization = .unavailable
    let runtime = AutomationLocationState(status: .unavailable)
    let location = AutomationLocation(latitude: 1.25, longitude: 2.5,
        timeZoneIdentifier: TimeZone.current.identifier,
        capturedAt: Date().addingTimeInterval(-7200), source: .oneTime)
    let draft = AutomationLocationDraft(autoUpdateLocation: true, location: location, baseRevision: 7)
    let state = AutomationLocationEditorState(draft: draft,
        locator: AutomationLocationFormModel(provider: provider, initialState: runtime))
    state.editingStarted = true
    var editingRequests = 0, authorizationRequests = 0
    var dirtyEvents: [Bool] = []
    let content = {
        AutomationLocationEditor(state: state, locationState: runtime,
            beginEditing: { _ in editingRequests += 1; return true }, save: { _ in }, cancel: {},
            dirtyChanged: { dirtyEvents.append($0) },
            retrySetup: { authorizationRequests += 1 })
            .environment(\.locale, AppLanguage.current.locale)
    }
    let size = CGSize(width: 620, height: 360)
    let (firstHost, firstWindow) = LayoutTestSupport.mount(content(), size: size)
    var firstMounted = true
    defer { if firstMounted { LayoutTestSupport.unmount(firstWindow) } }
    for _ in 0..<3 { firstHost.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
    let latitude = try #require(locationEditorTextFields(in: firstHost).first { $0.stringValue == "1.25" })
    #expect(firstWindow.makeFirstResponder(latitude))
    latitude.stringValue = "-"
    latitude.currentEditor()?.string = "-"
    let delegate = try #require(latitude.delegate)
    delegate.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: latitude))
    for _ in 0..<3 { firstHost.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
    #expect(state.latitudeText == "-" && state.isDirty && state.manualTouched && state.editingStarted)
    #expect(state.draft.location == location && editingRequests == 0)
    LayoutTestSupport.unmount(firstWindow); firstMounted = false
    #expect(state.latitudeText == "-" && state.isDirty && dirtyEvents.last == true)

    let (secondHost, secondWindow) = LayoutTestSupport.mount(content(), size: size)
    defer { LayoutTestSupport.unmount(secondWindow) }
    for _ in 0..<3 { secondHost.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
    #expect(locationEditorTextFields(in: secondHost).contains { $0.stringValue == "-" })
    #expect(state.latitudeText == "-" && state.isDirty && state.draft.location == location)
    #expect(dirtyEvents.last == true && editingRequests == 0)
    #expect(provider.requests == 0 && authorizationRequests == 0)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true]) @MainActor
func healthyAutomaticLocationHidesUntouchedFallbackButPreservesAnEditedDraft(manuallyEdited: Bool) async throws {
    LayoutTestSupport.prepareApplication()
    let provider = LocationEditorProvider()
    let initialRuntime = AutomationLocationState(status: .unavailable)
    let location = AutomationLocation(latitude: 1.25, longitude: 2.5,
        timeZoneIdentifier: TimeZone.current.identifier,
        capturedAt: Date().addingTimeInterval(-7200), source: .oneTime)
    let state = AutomationLocationEditorState(
        draft: AutomationLocationDraft(autoUpdateLocation: true, location: location, baseRevision: 7),
        locator: AutomationLocationFormModel(provider: provider, initialState: initialRuntime))
    state.editingStarted = manuallyEdited
    var editingRequests = 0
    let content = { (status: AutomationLocationStatus) in
        AutomationLocationEditor(state: state, locationState: AutomationLocationState(status: status), backgroundExpected: true,
            beginEditing: { _ in editingRequests += 1; return true }, save: { _ in }, cancel: {})
            .environment(\.locale, AppLanguage.current.locale)
    }
    let (host, window) = LayoutTestSupport.mount(content(.unavailable), size: CGSize(width: 620, height: 360))
    defer { LayoutTestSupport.unmount(window) }
    for _ in 0..<3 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
    #expect(locationEditorTextFields(in: host).count == (manuallyEdited ? 2 : 0))
    if manuallyEdited {
        let latitude = try #require(locationEditorTextFields(in: host).first { $0.stringValue == "1.25" })
        #expect(window.makeFirstResponder(latitude))
        latitude.stringValue = "1.5"
        latitude.currentEditor()?.string = "1.5"
        let delegate = try #require(latitude.delegate)
        delegate.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: latitude))
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        #expect(state.manualTouched && state.isDirty)
    }
    let draftBeforeRecovery = state.draft
    host.rootView = content(.ready)
    for _ in 0..<3 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
    #expect(state.locator.automaticPermissionAllowed && state.locator.automaticError == nil)
    #expect(state.locator.manualEntryAllowed)
    let fields = locationEditorTextFields(in: host)
    #expect(fields.count == (manuallyEdited ? 2 : 0))
    if manuallyEdited { #expect(fields.contains { $0.stringValue == "1.5" }) }
    #expect(state.draft == draftBeforeRecovery && state.isDirty == manuallyEdited)
    #expect(editingRequests == 0 && provider.requests == 0)
}

@Test(arguments: [AutomationLocationStatus.denied, .failed, .unavailable]) @MainActor
func manualLocationModeHidesHistoricalAutomaticFailures(status: AutomationLocationStatus) {
    let provider = LocationEditorProvider(), runtime = AutomationLocationState(status: status)
    let location = AutomationLocation(latitude: 1.25, longitude: 2.5,
        timeZoneIdentifier: TimeZone.current.identifier, capturedAt: Date(), source: .manual)
    let state = AutomationLocationEditorState(draft: AutomationLocationDraft(location: location, baseRevision: 7),
        locator: AutomationLocationFormModel(provider: provider, initialState: runtime))
    #expect(state.locator.automaticError != nil)
    #expect(!state.needsAutomaticSetup && state.displayedAutomaticError == nil && !state.showsLocationSettings)
    #expect(state.locator.manualEntryAllowed && state.draft.location == location && !state.isDirty)
    #expect(provider.requests == 0)
    state.draft.autoUpdateLocation = true
    #expect(state.needsAutomaticSetup == (status != .failed) && state.displayedAutomaticError != nil)
    #expect(state.showsLocationSettings == (status == .denied))
}

@Test(.timeLimit(.minutes(1))) @MainActor
func manualLocationModeKeepsIndependentLocateFailureAndSavedCoordinates() async {
    let provider = LocationEditorProvider(); provider.result = .denied
    let runtime = AutomationLocationState(status: .failed)
    let location = AutomationLocation(latitude: 1.25, longitude: 2.5,
        timeZoneIdentifier: TimeZone.current.identifier, capturedAt: Date(), source: .manual)
    let draft = AutomationLocationDraft(location: location, baseRevision: 7)
    let state = AutomationLocationEditorState(draft: draft,
        locator: AutomationLocationFormModel(provider: provider, initialState: runtime))
    state.editingStarted = true
    state.locator.request()
    while state.locator.busy { await Task.yield() }
    #expect(provider.requests == 1 && state.locator.error == L10n.text("automation.location_denied"))
    #expect(state.showsLocationSettings && !state.needsAutomaticSetup && state.displayedAutomaticError == nil)
    #expect(state.draft == draft && !state.isDirty && state.locator.manualEntryAllowed)
    state.locator.cancel()
    #expect(state.draft == draft && state.draft.location?.isValid == true)
}

@Test @MainActor func manualLocationModeShowsFailureFromAnExplicitAutomaticSetupAttempt() throws {
    let provider = LocationEditorProvider()
    let state = AutomationLocationEditorState(draft: AutomationLocationDraft(baseRevision: 7),
        locator: AutomationLocationFormModel(provider: provider))
    let token = try #require(state.beginAutomaticSetup())
    #expect(state.locator.automaticBusy && state.automaticSetupAttempted)
    let failure = AutomationLocationSetupOutcome(failure: BackendFailure(
        code: "automation_blocked", message: "Synthetic authorization failure"))
    #expect(!state.locator.finishAutomaticSetup(failure, token: token))
    #expect(!state.draft.autoUpdateLocation && state.needsAutomaticSetup)
    #expect(state.displayedAutomaticError == L10n.text("automation.location_setup_incomplete"))
    #expect(provider.requests == 0)
    // Explicit Cancel replaces the form with the saved draft, removing only the
    // abandoned setup feedback while keeping saved manual location policy.
    let afterCancel = AutomationLocationEditorState(draft: state.initialDraft,
        locator: AutomationLocationFormModel(provider: provider))
    #expect(!afterCancel.needsAutomaticSetup && afterCancel.displayedAutomaticError == nil)
    state.useManualLocation()
    #expect(!state.needsAutomaticSetup && state.displayedAutomaticError == nil && !state.draft.autoUpdateLocation)
}
