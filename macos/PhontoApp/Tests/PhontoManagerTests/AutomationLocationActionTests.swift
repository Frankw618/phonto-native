import AppKit
import SwiftUI
import Foundation
import Testing
import PhontoCore
@testable import PhontoManager

@MainActor private final class LocationActionService: AutomationServiceManaging {
    var status: AutomationServiceStatus = .notRegistered
    func enable() async throws { Issue.record("Location actions must not enable wallpaper switching") }
    func stopAndUnregister(timeout: Duration) async throws -> AutomationStopRequest? { nil }
}
@MainActor private final class LocationActionAuthorizer: AutomationLocationAuthorizationCoordinating {
    var outcome: AutomationLocationSetupOutcome
    var beforeResult: (() throws -> Void)?
    var requests = 0
    init(_ outcome: AutomationLocationSetupOutcome) { self.outcome = outcome }
    func authorize(expectedRevision: UInt64?) async -> AutomationLocationSetupOutcome {
        requests += 1
        do { try beforeResult?() } catch { Issue.record(error) }
        return outcome
    }
    func cancel() {}
}
@MainActor private final class LocationActionProvider: AutomationLocationProviding {
    var authorization: AutomationLocationAuthorization = .authorized
    var result: AutomationLocationUpdate
    var requests = 0
    var hold = false
    var waiting: CheckedContinuation<Void, Never>?
    init(_ result: AutomationLocationUpdate) { self.result = result }
    func request(allowAuthorizationPrompt: Bool) async -> AutomationLocationUpdate {
        requests += 1
        if hold { await withCheckedContinuation { waiting = $0 } }
        return result
    }
    func cancel() {}
    func release() { waiting?.resume(); waiting = nil }
}
private actor LocationActionBackend: WallpaperBackend {
    func performRequest(_ arguments: [String], expectedCommand: String,
                        progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        Issue.record("Location controls must not invoke the wallpaper backend")
        throw BackendFailure(code: "test_unexpected_io", message: "Unexpected wallpaper request")
    }
}
private func actionFix(at date: Date = Date(), latitude: Double = 3) -> AutomationLocationFix {
    AutomationLocationFix(latitude: latitude, longitude: 4, timestamp: date,
        horizontalAccuracy: 50, systemTimeZoneID: TimeZone.current.identifier)
}
private func actionLocation(at date: Date = Date(), latitude: Double = 1) -> AutomationLocation {
    AutomationLocation(latitude: latitude, longitude: 2, timeZoneIdentifier: TimeZone.current.identifier,
        capturedAt: date, source: .oneTime)
}
@MainActor private struct LocationActionFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("phonto-location-actions-\(UUID())")
    let model: AutomationViewModel
    let authorizer: LocationActionAuthorizer
    let provider: LocationActionProvider
    let library = AppStore(client: LocationActionBackend())
    init(automatic: Bool = false, outcome: AutomationLocationSetupOutcome? = nil) throws {
        let now = Date(), fix = actionFix(at: now)
        authorizer = LocationActionAuthorizer(outcome ?? .init(evidence: .init(authorization: .authorized, usableFix: true, fix: fix)))
        provider = LocationActionProvider(.fix(fix))
        let storage = AutomationStore(directory: root)
        _ = try storage.saveRules(AutomationDocument(globalEnabled: false,
            location: actionLocation(at: now.addingTimeInterval(-7200)), autoUpdateLocation: automatic,
            presets: [], activePresetID: nil), expectedRevision: nil)
        _ = try storage.saveRuntime(AutomationRuntime(locationState: .init(status: .failed,
            fix: actionFix(at: now.addingTimeInterval(-3600), latitude: 2),
            lastAttemptAt: now.addingTimeInterval(-1800), failureMessage: "Old sampling failure")), expectedRevision: nil)
        model = AutomationViewModel(directory: root, service: LocationActionService(),
            locationAuthorization: authorizer, locationProvider: provider)
        model.refresh()
    }
    func dispose() { try? FileManager.default.removeItem(at: root) }
}

@Test(arguments: [false, true]) @MainActor
func automaticLocationEnableAndRetryCommitWithoutDraftAndSurviveReopen(alreadyEnabled: Bool) async throws {
    let fixture = try LocationActionFixture(automatic: alreadyEnabled); defer { fixture.dispose() }
    let model = fixture.model, runtimeURL = fixture.root.appendingPathComponent("runtime.json")
    let runtimeBytes = try Data(contentsOf: runtimeURL)
    let operation = try #require(model.authorizeLocation(library: fixture.library))
    #expect(model.busy && !model.hasPresentedEditor && !model.hasUnsavedChanges)
    await operation.value
    let saved = try #require(try model.storage.loadRules())
    #expect(saved.autoUpdateLocation && !saved.globalEnabled && saved.presets.isEmpty)
    #expect(saved.location?.latitude == 3 && !model.busy && model.failure == nil)
    #expect(model.locationFormState.displayedAutomaticError == nil && !model.locationFormState.needsAutomaticSetup)
    #expect(fixture.authorizer.requests == 1 && fixture.provider.requests == 0)
    #expect(try Data(contentsOf: runtimeURL) == runtimeBytes)
    let reopened = AutomationViewModel(directory: fixture.root, service: LocationActionService())
    reopened.refresh()
    #expect(reopened.resolvedLocationSnapshot?.latitude == 3)
    #expect(reopened.locationFormState.displayedAutomaticError == nil && !reopened.locationFormState.needsAutomaticSetup)
    #expect(!reopened.hasPresentedEditor && !reopened.hasUnsavedChanges)
}

@Test(arguments: ["denied", "cancelled", "cancelled-evidence", "sample-failed", "unusable-sample", "cleanup-failed"]) @MainActor
func automaticLocationPermissionAndAcquisitionHaveIndependentOutcomes(kind: String) async throws {
    let outcome: AutomationLocationSetupOutcome
    switch kind {
    case "denied": outcome = .init(evidence: .init(authorization: .denied, usableFix: false))
    case "cancelled": outcome = .init(cancelled: true)
    case "cancelled-evidence": outcome = .init(evidence: .init(authorization: .authorized, usableFix: true, cancelled: true, fix: actionFix()))
    case "unusable-sample": outcome = .init(evidence: .init(authorization: .authorized, usableFix: false, fix: actionFix()))
    case "sample-failed": outcome = .init(evidence: .init(authorization: .authorized, usableFix: false))
    default: outcome = .init(evidence: .init(authorization: .authorized, usableFix: true, fix: actionFix()),
        failure: BackendFailure(code: "automation_blocked", message: "Cleanup did not finish"))
    }
    let fixture = try LocationActionFixture(outcome: outcome); defer { fixture.dispose() }
    await fixture.model.authorizeLocation(library: fixture.library)?.value
    let saved = try #require(try fixture.model.storage.loadRules())
    #expect(saved.autoUpdateLocation == (kind == "sample-failed" || kind == "unusable-sample"))
    #expect(saved.location?.latitude == 1 && !fixture.model.hasUnsavedChanges && !fixture.model.hasPresentedEditor)
    if kind == "sample-failed" || kind == "unusable-sample" {
        #expect(fixture.model.locationFormState.displayedAutomaticError != nil)
        #expect(!fixture.model.locationFormState.needsAutomaticSetup)
    }
    if kind == "denied" { #expect(fixture.model.locationFormState.showsLocationSettings) }
    if kind == "cleanup-failed" { #expect(fixture.model.failure != nil) }
}

@Test(arguments: [false, true]) @MainActor
func oneTimeLocateSavesImmediatelyWithoutChangingLocationMode(automatic: Bool) async throws {
    let fixture = try LocationActionFixture(automatic: automatic); defer { fixture.dispose() }
    await fixture.model.locate()?.value
    let saved = try #require(try fixture.model.storage.loadRules())
    #expect(saved.autoUpdateLocation == automatic && saved.location?.latitude == 3)
    #expect(!fixture.model.hasUnsavedChanges && !fixture.model.hasPresentedEditor && fixture.model.failure == nil)
    let bytes = try Data(contentsOf: fixture.root.appendingPathComponent("rules.json"))
    fixture.provider.result = .failed("Temporary sampling error")
    await fixture.model.locate()?.value
    #expect(try Data(contentsOf: fixture.root.appendingPathComponent("rules.json")) == bytes)
    #expect(fixture.model.locationLocator.error != nil && !fixture.model.locationFormState.needsAutomaticSetup)
}

@Test @MainActor func disablingAutomaticLocationFreezesNewestEffectivePositionImmediately() throws {
    let fixture = try LocationActionFixture(automatic: true); defer { fixture.dispose() }
    fixture.model.disableAutomaticLocation()
    let saved = try #require(try fixture.model.storage.loadRules())
    #expect(!saved.autoUpdateLocation && saved.location?.latitude == 2)
    #expect(saved.location?.capturedAt == fixture.model.runtime?.locationState.fix?.timestamp)
    #expect(!fixture.model.hasPresentedEditor && !fixture.model.hasUnsavedChanges && fixture.provider.requests == 0)
}

@Test @MainActor func manualLocationSaveUsesFixedPositionAndCancelKeepsSavedBytes() throws {
    let fixture = try LocationActionFixture(automatic: true); defer { fixture.dispose() }
    let model = fixture.model, url = fixture.root.appendingPathComponent("rules.json")
    let bytes = try Data(contentsOf: url), state = model.locationFormState
    #expect(model.beginLocationEditing(state.draft))
    state.beginManualEditing(location: model.resolvedLocationSnapshot)
    state.latitudeText = "-"
    #expect(state.manualDraft() == nil)
    model.dismissLocationEditor()
    #expect(try Data(contentsOf: url) == bytes)
    let second = model.locationFormState
    #expect(model.beginLocationEditing(second.draft))
    second.beginManualEditing(location: model.resolvedLocationSnapshot)
    second.latitudeText = "12.5"; second.longitudeText = "20.5"
    model.saveLocationDraft(try #require(second.manualDraft()))
    let saved = try #require(try model.storage.loadRules())
    #expect(!saved.autoUpdateLocation && saved.location?.latitude == 12.5 && saved.location?.source == .manual)
    #expect(!model.hasPresentedEditor && !model.hasUnsavedChanges)
}

@Test @MainActor func locationOptInRejectsAConcurrentSettingsChange() async throws {
    let fixture = try LocationActionFixture(); defer { fixture.dispose() }
    let storage = fixture.model.storage
    fixture.authorizer.beforeResult = {
        var other = try #require(try storage.loadRules())
        other.location = actionLocation(latitude: 9)
        _ = try storage.saveRules(other, expectedRevision: other.revision)
    }
    await fixture.model.authorizeLocation(library: fixture.library)?.value
    let saved = try #require(try storage.loadRules())
    #expect(saved.location?.latitude == 9 && !saved.autoUpdateLocation)
    #expect(fixture.model.failure != nil && !fixture.model.hasUnsavedChanges)
}

@Test(.timeLimit(.minutes(1))) @MainActor func cancelledLocateDrainsWithoutSavingItsLateSample() async throws {
    let fixture = try LocationActionFixture(); defer { fixture.dispose() }
    let url = fixture.root.appendingPathComponent("rules.json"), bytes = try Data(contentsOf: url)
    fixture.provider.hold = true
    let task = try #require(fixture.model.locate())
    while fixture.provider.waiting == nil { await Task.yield() }
    fixture.model.cancelLocationAuthorization()
    #expect(fixture.model.busy && !fixture.model.hasUnsavedChanges)
    fixture.provider.release(); await task.value
    #expect(!fixture.model.busy && !fixture.model.locationLocator.busy)
    #expect(try Data(contentsOf: url) == bytes)
}

@Test @MainActor func foregroundSuccessDoesNotClearANewerBackgroundPermissionDenial() throws {
    let form = AutomationLocationFormModel(provider: LocationActionProvider(.fix(actionFix())))
    form.receiveAutomaticState(.init(status: .denied, lastAttemptAt: Date()), savedLocation: actionLocation(), backgroundExpected: true)
    #expect(form.automaticAuthorizationDenied && form.automaticSetupRequired)
    form.receiveAutomaticState(.init(status: .failed, lastAttemptAt: Date().addingTimeInterval(-60)),
        savedLocation: actionLocation(), backgroundExpected: true)
    #expect(form.automaticError == nil && !form.automaticSetupRequired)
}

@Test(.timeLimit(.minutes(1))) @MainActor
func nativeLocationImmediateAndManualStatesFitBothWidths() async throws {
    LayoutTestSupport.prepareApplication()
    for width in [360.0, 720.0] {
        let fixture = try LocationActionFixture(); defer { fixture.dispose() }
        let model = fixture.model
        func content() -> AutomationLocationEditor {
            AutomationLocationEditor(state: model.locationFormState,
                isEditing: model.locationEditor != nil,
                liveLocation: model.resolvedLocationSnapshot, locationState: model.runtime?.locationState,
                beginEditing: model.beginLocationEditing, save: model.saveLocationDraft, cancel: model.dismissLocationEditor,
                dirtyChanged: { model.hasUnsavedLocationChanges = $0 },
                setAutomatic: { if $0 { model.authorizeLocation(library: fixture.library) } else { model.disableAutomaticLocation() } },
                locate: { model.locate() }, retrySetup: { model.authorizeLocation(library: fixture.library) })
        }
        let (host, window) = LayoutTestSupport.mount(content(), size: CGSize(width: width, height: 350))
        defer { LayoutTestSupport.unmount(window) }
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        #expect(fixture.provider.requests == 0 && fixture.authorizer.requests == 0 && !model.hasPresentedEditor)
        await model.authorizeLocation(library: fixture.library)?.value
        host.rootView = content()
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.document.autoUpdateLocation && !model.hasPresentedEditor && !model.hasUnsavedChanges)
        #expect(host.fittingSize.width <= width + 1 && host.fittingSize.height <= 350)
        try LayoutTestSupport.snapshot(host, name: "location-immediate-automatic-\(Int(width))")
        let manual = model.locationFormState
        #expect(model.beginLocationEditing(manual.draft))
        manual.beginManualEditing(location: model.resolvedLocationSnapshot)
        host.rootView = content()
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.hasPresentedEditor && model.hasUnsavedChanges)
        #expect(host.fittingSize.width <= width + 1 && host.fittingSize.height <= 350)
        try LayoutTestSupport.snapshot(host, name: "location-manual-only-save-\(Int(width))")
        model.saveLocationDraft(try #require(manual.manualDraft()))
        host.rootView = content()
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        #expect(!model.document.autoUpdateLocation && model.document.location?.source == .manual)
        #expect(!model.hasPresentedEditor && !model.hasUnsavedChanges)
    }
}

@Test @MainActor func noSampleRetryStillDetectsConcurrentSettingsAndDoesNotClaimACommit() async throws {
    let fixture = try LocationActionFixture(automatic: true,
        outcome: .init(evidence: .init(authorization: .authorized, usableFix: false)))
    defer { fixture.dispose() }
    let storage = fixture.model.storage
    fixture.authorizer.beforeResult = {
        var other = try #require(try storage.loadRules())
        other.autoUpdateLocation = false
        _ = try storage.saveRules(other, expectedRevision: other.revision)
    }
    await fixture.model.authorizeLocation(library: fixture.library)?.value
    #expect(try storage.loadRules()?.autoUpdateLocation == false)
    #expect(fixture.model.failure != nil)
}

@Test @MainActor func authorizationAndStatusRefreshFailuresRemainSeparatelyReported() async throws {
    let fixture = try LocationActionFixture(outcome: .init(failure: .init(code: "automation_blocked", message: "Original setup failure")))
    defer { fixture.dispose() }
    fixture.authorizer.beforeResult = {
        try Data("invalid synthetic checkpoint".utf8).write(to: fixture.root.appendingPathComponent("runtime.json"))
    }
    await fixture.model.authorizeLocation(library: fixture.library)?.value
    #expect(fixture.model.failure?.message.contains("Original setup failure") == true)
    #expect(fixture.model.failure?.message.contains("Status refresh also failed") == true)
    #expect(!fixture.model.document.autoUpdateLocation && !fixture.model.busy)
}

@Test @MainActor func cancelledOneTimeRequestBeforeTaskStartsCannotPromptOrCancelItsReplacement() async throws {
    let provider = LocationActionProvider(.fix(actionFix()))
    let form = AutomationLocationFormModel(provider: provider)
    let cancelled = try #require(form.request())
    form.cancel()
    let replacement = try #require(form.request())
    await cancelled.value; await replacement.value
    #expect(provider.requests == 1 && form.coordinate?.latitude == 3 && !form.busy)
}

@Test(arguments: [false, true]) @MainActor
func newerBackgroundSuccessClearsDeniedPermissionButCannotHideUnfinishedSetup(lifecycleFailure: Bool) throws {
    let form = AutomationLocationFormModel(provider: LocationActionProvider(.fix(actionFix())))
    let token = try #require(form.beginAutomaticSetup())
    let outcome = lifecycleFailure
        ? AutomationLocationSetupOutcome(failure: .init(code: "automation_blocked", message: "Cleanup incomplete"))
        : AutomationLocationSetupOutcome(evidence: .init(authorization: .denied, usableFix: false))
    #expect(!form.finishAutomaticSetup(outcome, token: token))
    let later = Date().addingTimeInterval(1)
    form.receiveAutomaticState(.init(status: .ready, fix: actionFix(at: later), lastAttemptAt: later),
        savedLocation: nil, backgroundExpected: true)
    #expect(form.automaticSetupRequired == lifecycleFailure)
    #expect((form.automaticError != nil) == lifecycleFailure)
    #expect(form.automaticPermissionAllowed)
}
