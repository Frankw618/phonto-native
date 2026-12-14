import Darwin
import AppKit
import Foundation
import PhontoCore
import SwiftUI
import Testing
@testable import PhontoManager

@MainActor private final class AutomationUIService: AutomationServiceManaging {
    var status: AutomationServiceStatus = .notRegistered
    var registrations = 0
    var stops = 0
    var requiresApproval = false
    var gate: AutomationUITestGate?
    var beforeEnable: (() throws -> Void)?
    func enable() async throws {
        registrations += 1
        try beforeEnable?()
        await gate?.wait()
        if requiresApproval {
            status = .requiresApproval
            throw BackendFailure(code: "automation_blocked", message: "Synthetic approval required")
        }
        status = .enabled
    }
    @discardableResult func stopAndUnregister(timeout: Duration) async throws -> AutomationStopRequest? {
        stops += 1
        await gate?.wait()
        status = .notRegistered; return nil
    }
}

@MainActor private final class AutomationUIProvider: AutomationLocationProviding {
    var authorization: AutomationLocationAuthorization = .authorized
    var requests = 0
    var cancellations = 0
    var gate: AutomationUITestGate?
    var result: AutomationLocationUpdate = .failed("Synthetic unavailable location")
    func request(allowAuthorizationPrompt: Bool) async -> AutomationLocationUpdate {
        requests += 1
        await gate?.wait()
        return result
    }
    func cancel() { cancellations += 1 }
}

@Test @MainActor func savedSuccessfulLocationDoesNotRestoreHistoricalErrorOnReopen() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(), zone = TimeZone.current.identifier
    let storage = AutomationStore(directory: root)
    let old = AutomationLocationFix(latitude: 1, longitude: 2, timestamp: now.addingTimeInterval(-3600),
        horizontalAccuracy: 100, systemTimeZoneID: zone)
    _ = try storage.saveRuntime(AutomationRuntime(locationState: AutomationLocationState(status: .failed,
        fix: old, lastAttemptAt: now.addingTimeInterval(-1800), failureMessage: "Earlier failure")), expectedRevision: nil)
    _ = try storage.saveRules(AutomationDocument(globalEnabled: false,
        location: AutomationLocation(latitude: 3, longitude: 4, timeZoneIdentifier: zone,
            capturedAt: now, source: .oneTime), autoUpdateLocation: true, presets: [], activePresetID: nil),
        expectedRevision: nil)
    let model = AutomationViewModel(directory: root, service: AutomationUIService())
    model.refresh()
    #expect(model.resolvedLocationSnapshot?.latitude == 3)
    #expect(model.locationFormState.displayedAutomaticError == nil)
    #expect(!model.locationFormState.needsAutomaticSetup)
    #expect(!model.hasPresentedEditor && !model.hasUnsavedChanges)
}

private actor AutomationUITestGate {
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { if !released { await withCheckedContinuation { continuation = $0 } } }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

private actor AutomationUIBackend: WallpaperBackend {
    var calls: [String] = []
    let installGate: AutomationUITestGate?
    let firstListGate: AutomationUITestGate?
    let listResults: [BackendEvent]
    let listFailures: Set<Int>
    var listCount = 0
    init(installGate: AutomationUITestGate? = nil, firstListGate: AutomationUITestGate? = nil,
         listResults: [BackendEvent] = [], listFailures: Set<Int> = []) {
        self.installGate = installGate; self.firstListGate = firstListGate; self.listResults = listResults
        self.listFailures = listFailures
    }
    func performRequest(_ arguments: [String], expectedCommand: String,
             progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        calls.append(expectedCommand)
        if expectedCommand == "activate" {
            throw BackendFailure(code: "test_unexpected_io", message: "The manager must not activate a preset directly.")
        }
        if expectedCommand == "install" {
            await installGate?.wait()
            return try BackendEvent.decode(JSONSerialization.data(withJSONObject: [
                "version": 1, "type": "result", "command": "install", "status": "imported", "asset_id": automationFixtureID
            ]))
        }
        let index = listCount
        listCount += 1
        if index == 0 { await firstListGate?.wait() }
        if listFailures.contains(index) { throw BackendFailure(code: "io_error", message: "Synthetic list failure") }
        if !listResults.isEmpty { return listResults[min(index, listResults.count - 1)] }
        return try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"list","backend_state":"ready","catalog_compatibility":{"state":"compatible","local_version":2,"system_version":2,"can_upgrade":false},"items":[],"capabilities":{"activation_v1":true}}"#.utf8))
    }
}

@Test @MainActor func automationFailedLibraryReadsBackOffAndCapAtThirtySeconds() async {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    final class Clock { var instant = 100.0 }
    let clock = Clock()
    let model = AutomationViewModel(directory: directory, service: AutomationUIService(), libraryRefreshNow: { clock.instant })
    let backend = AutomationUIBackend(listFailures: Set(0..<7))
    let library = catalogReadyFixture(AppStore(client: backend))
    model.requestLibraryRefresh()
    await model.refreshLibraryIfNeeded(library)
    #expect(await backend.calls.count == 1)
    for (index, delay) in [2.0, 4, 8, 16, 30, 30, 30].enumerated() {
        let deadline = clock.instant + delay
        clock.instant = deadline - 0.1
        await model.refreshLibraryIfNeeded(library)
        #expect(await backend.calls.count == index + 1)
        clock.instant = deadline
        await model.refreshLibraryIfNeeded(library)
        #expect(await backend.calls.count == index + 2)
    }
    #expect(library.libraryRefreshFailure == nil)
    clock.instant += 100
    await model.refreshLibraryIfNeeded(library)
    #expect(await backend.calls.count == 8)
    model.requestLibraryRefresh()
    await model.refreshLibraryIfNeeded(library)
    #expect(await backend.calls.count == 9)
}

@Test @MainActor func successfulManualLibraryRefreshSatisfiesAnAutomaticRetry() async {
    let model = AutomationViewModel(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
        service: AutomationUIService(), libraryRefreshNow: { 100 })
    let backend = AutomationUIBackend(listFailures: [0])
    let library = catalogReadyFixture(AppStore(client: backend))
    model.requestLibraryRefresh()
    await model.refreshLibraryIfNeeded(library)
    #expect(library.libraryRefreshFailure != nil)
    await library.refresh()?.value
    #expect(library.libraryRefreshFailure == nil)
    await model.refreshLibraryIfNeeded(library)
    #expect(await backend.calls.count == 2)
}

@Test(.timeLimit(.minutes(1))) @MainActor func newerAutomationRefreshBypassesAnOlderFailedReadBackoff() async {
    let model = AutomationViewModel(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
        service: AutomationUIService(), libraryRefreshNow: { 100 })
    let gate = AutomationUITestGate()
    let backend = AutomationUIBackend(firstListGate: gate, listFailures: [0])
    let library = catalogReadyFixture(AppStore(client: backend))
    model.requestLibraryRefresh()
    let first = Task { await model.refreshLibraryIfNeeded(library) }
    while await backend.calls.isEmpty { await Task.yield() }
    model.requestLibraryRefresh()
    await model.refreshLibraryIfNeeded(library)
    #expect(await backend.calls.count == 1)
    await gate.release(); await first.value
    await model.refreshLibraryIfNeeded(library)
    #expect(await backend.calls.count == 2 && library.libraryRefreshFailure == nil)
}

private let automationFixtureID = "11111111-2222-4333-8444-555555555555"

@MainActor private struct AutomationBadgeFixture: View {
    @Bindable var model: AutomationViewModel
    var body: some View {
        AutomationCurrentPresetBadge(isEnabled: model.document.globalEnabled, isRunning: model.isRunning)
            .frame(width: 160, height: 40, alignment: .leading)
            .background(Color.white)
            .environment(\.colorScheme, .light)
    }
}

@MainActor private func automationBadgeGreenPixels(_ host: NSView) throws -> Int {
    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: bitmap)
    var green = 0
    for y in 0..<bitmap.pixelsHigh {
        for x in 0..<bitmap.pixelsWide {
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            if color.greenComponent > 0.3 && color.greenComponent > color.redComponent + 0.12 &&
                color.greenComponent > color.blueComponent + 0.12 { green += 1 }
        }
    }
    return green
}

@Test @MainActor func currentPresetBadgeOnlyUsesGreenForVerifiedRunning() async throws {
    LayoutTestSupport.prepareApplication()
    let service = AutomationUIService()
    let model = AutomationViewModel(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
        service: service)
    let preset = AutomationPreset(name: "Daily", rules: [])
    model.document = AutomationDocument(presets: [preset], activePresetID: preset.id)
    let (host, window) = LayoutTestSupport.mount(AutomationBadgeFixture(model: model), size: CGSize(width: 160, height: 40))
    defer { LayoutTestSupport.unmount(window) }
    // A stale running flag must not make a disabled preset look active.
    for (enabled, verified, unavailable, failure, expectsGreen) in [
        (false, true, false, false, false), (true, false, false, false, false),
        (true, true, false, false, true), (true, true, true, false, false),
        (true, true, false, true, false)
    ] {
        model.document.globalEnabled = enabled
        model.serviceState = .enabled
        model.agentRunning = verified
        model.agentUnavailable = unavailable
        model.runtime = failure ? AutomationRuntime(failureMessage: "Synthetic failure") : nil
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(15)) }
        // A hidden NSHostingView has no dependable public accessibility tree.
        // The production label has one unchanged localization key for every
        // state; verify the state-dependent pixels and preserved selection here.
        let green = try automationBadgeGreenPixels(host)
        #expect(expectsGreen ? green > 10 : green == 0)
        #expect(model.document.activePresetID == preset.id)
    }
    #expect(service.registrations == 0 && service.stops == 0)
}

private func automationFixtureItem(thumbnail: String? = nil) throws -> WallpaperItem {
    try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: [
        "id": automationFixtureID, "name": "Morning mountain — synthetic fixture",
        "resource_state": "ready", "selection": "not_selected", "can_delete": true,
        "video_path": "/synthetic/managed.mov", "thumbnail_path": thumbnail.map { $0 as Any } ?? NSNull()
    ]))
}

private func automationFixtureList(selection: String) throws -> BackendEvent {
    try BackendEvent.decode(JSONSerialization.data(withJSONObject: [
        "version": 1, "type": "result", "command": "list", "backend_state": "ready",
        "capabilities": ["activation_v1": true],
        "catalog_compatibility": ["state": "compatible", "local_version": 2, "system_version": 2, "can_upgrade": false],
        "items": [["id": automationFixtureID, "name": "Synthetic selection fixture",
                   "resource_state": "ready", "selection": selection, "can_delete": true,
                   "video_path": "/synthetic/managed.mov", "thumbnail_path": NSNull()]]
    ]))
}

@MainActor private func savePreset(_ model: AutomationViewModel, name: String = "Sunny") throws -> AutomationPreset {
    model.beginPresetCreation()
    var draft = try #require(model.presetEditor)
    draft.name = name; draft.rules[0].targetID = automationFixtureID
    model.savePresetDraft(draft)
    #expect(model.failure == nil)
    return try #require(model.document.presets.last)
}

/// Seed saved configuration without exercising the action under test or starting a service.
@MainActor private func seedCurrentPreset(_ model: AutomationViewModel, preset: AutomationPreset,
                                         enabled: Bool = false) throws {
    var saved = model.document
    saved.activePresetID = preset.id; saved.globalEnabled = enabled
    _ = try model.storage.saveRules(saved, expectedRevision: saved.revision)
    model.refresh()
}

@Test @MainActor func automationOpeningAndDraftingHaveNoWritesOrRegistration() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = AutomationUIService()
    let model = AutomationViewModel(directory: directory, service: service)
    model.refresh(); model.beginLocationEditing()
    #expect(model.loaded && model.document.presets.isEmpty)
    #expect(model.locationFormState.draft.location == nil)
    #expect(model.locationEditor != nil && model.hasPresentedEditor)
    model.beginPresetCreation()
    #expect(model.presetEditor == nil)
    model.dismissLocationEditor(); model.beginPresetCreation()
    #expect(model.presetEditor != nil && model.locationEditor == nil)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
    model.dismissPresetEditor()
    _ = try savePreset(model)
    #expect(model.document.presets.count == 1 && model.document.activePresetID == nil)
    #expect(!model.document.globalEnabled && service.registrations == 0)
    #expect(model.document.alignmentRequest == nil && !model.hasPresentedEditor)
    #expect(try model.storage.loadRuntime() == nil)
}

@Test @MainActor func automationLocationAndPresetDraftsSaveIndependentlyAndCancelPreservesThem() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = AutomationViewModel(directory: directory, service: AutomationUIService())
    model.refresh(); model.beginLocationEditing()
    var locationDraft = try #require(model.locationEditor)
    locationDraft.autoUpdateLocation = true
    locationDraft.location = AutomationLocation(latitude: 31.2, longitude: 121.5,
        timeZoneIdentifier: TimeZone.current.identifier, capturedAt: Date(), source: .manual)
    model.saveLocationDraft(locationDraft)
    #expect(model.document.presets.isEmpty && model.document.autoUpdateLocation)
    #expect(model.document.activePresetID == nil && model.document.alignmentRequest == nil)
    let location = model.document.location
    let preset = try savePreset(model)
    #expect(model.document.location == location && model.document.autoUpdateLocation)
    let bytes = try Data(contentsOf: directory.appendingPathComponent("rules.json"))
    model.beginPresetEditing(preset)
    var presetDraft = try #require(model.presetEditor); presetDraft.name = "Cancelled rename"
    model.dismissPresetEditor()
    model.savePresetDraft(presetDraft)
    model.beginLocationEditing()
    var cancelledLocation = try #require(model.locationEditor); cancelledLocation.autoUpdateLocation = false
    model.dismissLocationEditor()
    model.saveLocationDraft(cancelledLocation)
    #expect(try Data(contentsOf: directory.appendingPathComponent("rules.json")) == bytes)
    model.beginPresetEditing(preset)
    presetDraft = try #require(model.presetEditor); presetDraft.name = "Rainy"
    model.savePresetDraft(presetDraft)
    let saved = try #require(try model.storage.loadRules())
    #expect(saved.presets[0].name == "Rainy" && saved.autoUpdateLocation)
    #expect(saved.location == location && saved.location?.source == .manual)
    #expect(try model.storage.loadRuntime() == nil)
}

@Test @MainActor func automationPresetDraftRetainsRevisionAcrossBothRefreshPaths() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = AutomationViewModel(directory: directory, service: AutomationUIService())
    model.refresh(); let preset = try savePreset(model)
    model.beginPresetEditing(preset)
    var draft = try #require(model.presetEditor); draft.name = "Old draft"
    var external = model.document; external.presets[0].name = "New external name"
    _ = try model.storage.saveRules(external, expectedRevision: external.revision)
    model.refreshStatus(); model.refresh(); model.savePresetDraft(draft)
    #expect(model.failure != nil && model.presetEditor?.id == draft.id)
    #expect(try model.storage.loadRules()?.presets[0].name == "New external name")
}

@Test @MainActor func automationLocationDraftRetainsRevisionAcrossBothRefreshPaths() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = AutomationViewModel(directory: directory, service: AutomationUIService())
    model.refresh(); _ = try savePreset(model)
    model.beginLocationEditing()
    var draft = try #require(model.locationEditor)
    draft.location = AutomationLocation(latitude: 1, longitude: 2, timeZoneIdentifier: TimeZone.current.identifier)
    var external = model.document; external.presets[0].name = "New external name"
    _ = try model.storage.saveRules(external, expectedRevision: external.revision)
    model.refreshStatus(); model.refresh(); model.saveLocationDraft(draft)
    #expect(model.failure != nil && model.locationEditor?.id == draft.id)
    let saved = try #require(try model.storage.loadRules())
    #expect(saved.presets[0].name == "New external name" && saved.location == nil)
}

@Test @MainActor func automationDismissedDraftCannotSaveIntoAReopenedEditor() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = AutomationViewModel(directory: directory, service: AutomationUIService())
    model.refresh(); let preset = try savePreset(model)
    let bytes = try Data(contentsOf: directory.appendingPathComponent("rules.json"))
    model.beginPresetEditing(preset)
    var oldPreset = try #require(model.presetEditor); oldPreset.name = "Stale name"
    model.dismissPresetEditor(); model.beginPresetEditing(preset)
    let newPreset = try #require(model.presetEditor)
    #expect(newPreset.id == oldPreset.id && newPreset.editorSessionID != oldPreset.editorSessionID)
    model.savePresetDraft(oldPreset)
    #expect(model.presetEditor?.editorSessionID == newPreset.editorSessionID)
    #expect(try Data(contentsOf: directory.appendingPathComponent("rules.json")) == bytes)
    model.dismissPresetEditor(); model.beginLocationEditing()
    var oldLocation = try #require(model.locationEditor); oldLocation.autoUpdateLocation = true
    model.dismissLocationEditor(); model.beginLocationEditing()
    let newLocation = try #require(model.locationEditor)
    #expect(newLocation.id != oldLocation.id)
    model.saveLocationDraft(oldLocation)
    #expect(model.locationEditor?.id == newLocation.id)
    #expect(try Data(contentsOf: directory.appendingPathComponent("rules.json")) == bytes)
}

@Test @MainActor func automationUsePresetSavesEnabledSelectionAndAlignmentBeforeStartingService() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = AutomationUIService(), backend = AutomationUIBackend()
    let library = catalogReadyFixture(AppStore(client: backend))
    let model = AutomationViewModel(directory: directory, service: service)
    model.connectQuitLifecycle(to: library)
    model.refresh(); let preset = try savePreset(model)
    let revision = model.document.revision
    var seenAtStart: AutomationDocument?
    service.beforeEnable = { seenAtStart = try model.storage.loadRules() }
    let operation = try #require(model.setCurrentPreset(preset))
    await operation.value
    let saved = try #require(seenAtStart), request = try #require(saved.alignmentRequest)
    #expect(saved.globalEnabled && saved.activePresetID == preset.id && request.presetID == preset.id)
    #expect(saved.revision == revision + 1 && model.document == saved)
    #expect(service.registrations == 1 && service.stops == 0 && model.failure == nil)
    #expect(!model.agentRunning && model.alignmentDescription != nil)
    #expect(try model.storage.loadRuntime() == nil)
    #expect(await backend.calls.isEmpty)
}

@Test @MainActor func automationSwitchingCurrentPresetReusesServiceAndRequestsAlignmentOnce() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = AutomationUIService()
    let model = AutomationViewModel(directory: directory, service: service)
    model.refresh(); let first = try savePreset(model), second = try savePreset(model, name: "Evening")
    await model.setCurrentPreset(first)?.value
    let firstRequest = try #require(model.document.alignmentRequest)
    await model.setCurrentPreset(second)?.value
    let secondRequest = try #require(model.document.alignmentRequest)
    #expect(firstRequest.id != secondRequest.id && secondRequest.presetID == second.id)
    #expect(model.document.globalEnabled && service.registrations == 1 && service.stops == 0)
    let bytes = try Data(contentsOf: directory.appendingPathComponent("rules.json"))
    #expect(model.setCurrentPreset(second) == nil)
    #expect(try Data(contentsOf: directory.appendingPathComponent("rules.json")) == bytes)
}

@Test @MainActor func automationRenamingCurrentAndEditingInactivePresetDoNotRequestAlignment() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = AutomationViewModel(directory: directory, service: AutomationUIService())
    model.refresh(); let current = try savePreset(model), inactive = try savePreset(model, name: "Inactive")
    await model.setCurrentPreset(current)?.value
    let request = try #require(model.document.alignmentRequest)
    model.beginPresetEditing(try #require(model.document.activePreset))
    var draft = try #require(model.presetEditor); draft.name = "Renamed"
    model.savePresetDraft(draft)
    #expect(model.document.alignmentRequest == request && model.failure == nil)
    model.beginPresetEditing(inactive)
    draft = try #require(model.presetEditor); draft.rules[0].hour = 18
    model.savePresetDraft(draft)
    #expect(model.document.alignmentRequest == request && model.failure == nil)
    #expect(model.document.activePresetID == current.id)
}

@Test @MainActor func automationEditingCurrentRuleRequestsAlignmentButUnchangedSaveDoesNot() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = AutomationUIService()
    let model = AutomationViewModel(directory: directory, service: service)
    model.refresh(); let preset = try savePreset(model)
    await model.setCurrentPreset(preset)?.value
    let original = try #require(model.document.alignmentRequest)
    model.beginPresetEditing(try #require(model.document.activePreset))
    model.savePresetDraft(try #require(model.presetEditor))
    #expect(model.document.alignmentRequest == original)
    model.beginPresetEditing(try #require(model.document.activePreset))
    var draft = try #require(model.presetEditor); draft.rules[0].hour = 17
    model.savePresetDraft(draft)
    let changed = try #require(model.document.alignmentRequest)
    #expect(changed.id != original.id && changed.presetID == preset.id && model.failure == nil)
    #expect(service.registrations == 1 && service.stops == 0)
    await model.setEnabled(false)?.value
    model.beginPresetEditing(try #require(model.document.activePreset))
    draft = try #require(model.presetEditor); draft.rules[0].hour = 18
    model.savePresetDraft(draft)
    #expect(model.document.alignmentRequest == nil && !model.document.globalEnabled)
}

@Test(arguments: [false, true]) @MainActor
func automationLocationSaveRequestsAlignmentOnlyForActiveSolarRules(solar: Bool) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = AutomationViewModel(directory: directory, service: AutomationUIService())
    model.refresh(); let preset = try savePreset(model)
    if solar {
        model.beginPresetEditing(preset)
        var draft = try #require(model.presetEditor); draft.rules[0].kind = .solar
        model.savePresetDraft(draft)
    }
    await model.setCurrentPreset(try #require(model.document.presets.first))?.value
    let original = try #require(model.document.alignmentRequest)
    model.beginLocationEditing()
    var location = try #require(model.locationEditor)
    location.location = AutomationLocation(latitude: 1, longitude: 2, timeZoneIdentifier: TimeZone.current.identifier,
        capturedAt: Date(), source: .manual)
    model.saveLocationDraft(location)
    let saved = try #require(model.document.alignmentRequest)
    #expect((saved.id != original.id) == solar && model.failure == nil)
    #expect(model.document.activePresetID == preset.id && model.document.presets.count == 1)
    let revision = model.document.revision
    model.beginLocationEditing(); model.saveLocationDraft(try #require(model.locationEditor))
    #expect(model.document.alignmentRequest == saved && model.document.revision == revision)
}

@Test @MainActor func automationFailedPresetStartupKeepsSelectionWithoutClaimingSwitchingIsEnabled() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = AutomationUIService(); service.requiresApproval = true
    let model = AutomationViewModel(directory: directory, service: service)
    model.refresh(); let preset = try savePreset(model)
    await model.setCurrentPreset(preset)?.value
    let saved = try #require(try model.storage.loadRules())
    #expect(saved.activePresetID == preset.id && !saved.globalEnabled && saved.alignmentRequest == nil)
    #expect(model.serviceState == .requiresApproval && model.failure != nil && !model.agentRunning)
    service.requiresApproval = false
    await model.setCurrentPreset(preset)?.value
    #expect(model.document.globalEnabled && model.document.alignmentRequest?.presetID == preset.id)
    #expect(service.registrations == 2 && service.stops == 1 && model.failure == nil)
}

@Test @MainActor func automationLocationMetadataSaveDoesNotReapplyAnAlreadyAlignedSolarPreset() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = AutomationViewModel(directory: directory, service: AutomationUIService())
    model.refresh(); let preset = try savePreset(model)
    model.beginPresetEditing(preset)
    var presetDraft = try #require(model.presetEditor); presetDraft.rules[0].kind = .solar
    model.savePresetDraft(presetDraft)
    let captured = Date(timeIntervalSince1970: 1_792_195_200)
    model.beginLocationEditing()
    var locationDraft = try #require(model.locationEditor)
    locationDraft.location = AutomationLocation(latitude: 1, longitude: 2,
        timeZoneIdentifier: TimeZone.current.identifier, capturedAt: captured, source: .manual)
    model.saveLocationDraft(locationDraft)
    await model.setCurrentPreset(try #require(model.document.presets.first))?.value
    let request = try #require(model.document.alignmentRequest)
    model.runtime = AutomationRuntime(alignment: AutomationAlignmentState(request: request, phase: .applied))
    let revision = model.document.revision
    model.beginLocationEditing()
    locationDraft = try #require(model.locationEditor)
    #expect(!locationDraft.autoUpdateLocation)
    locationDraft.location?.capturedAt = captured.addingTimeInterval(60)
    locationDraft.location?.source = .oneTime
    model.saveLocationDraft(locationDraft)
    let saved = try #require(try model.storage.loadRules())
    #expect(saved.revision == revision + 1 && saved.location?.source == .oneTime)
    #expect(saved.location?.capturedAt == captured.addingTimeInterval(60))
    #expect(saved.alignmentRequest == request && model.currentAlignment?.phase == .applied)
    #expect(!model.hasPresentedEditor && model.failure == nil)
}

@Test(.timeLimit(.minutes(1))) @MainActor
func automationCompletedAlignmentRefreshWaitsForAnOlderLibraryReadThenCoalesces() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = AutomationViewModel(directory: directory, service: AutomationUIService())
    model.refresh(); let preset = try savePreset(model)
    await model.setCurrentPreset(preset)?.value
    let request = try #require(model.document.alignmentRequest)
    let gate = AutomationUITestGate()
    let backend = AutomationUIBackend(firstListGate: gate, listResults: [
        try automationFixtureList(selection: "not_selected"), try automationFixtureList(selection: "selected")
    ])
    let library = catalogReadyFixture(AppStore(client: backend))
    let oldRead = try #require(library.refresh())
    while await backend.calls.isEmpty { await Task.yield() }
    model.runtime = AutomationRuntime(alignment: AutomationAlignmentState(request: request, phase: .applied))
    await model.refreshLibraryIfNeeded(library)
    #expect(library.isReading)
    #expect(await backend.calls == ["list"])
    await gate.release(); await oldRead.value
    #expect(library.items.first?.selection == "not_selected")
    await model.refreshLibraryIfNeeded(library)
    #expect(library.items.first?.selection == "selected")
    #expect(await backend.calls == ["list", "list"])
    await model.refreshLibraryIfNeeded(library)
    #expect(await backend.calls == ["list", "list"])
    #expect(model.currentAlignment?.phase == .applied && model.failure == nil)
}

@Test @MainActor func automationPresetCreationAndDeletionDoNotSelectAReplacement() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = AutomationUIService()
    let model = AutomationViewModel(directory: directory, service: service)
    model.refresh(); let first = try savePreset(model)
    await model.setCurrentPreset(first)?.value
    let request = try #require(model.document.alignmentRequest)
    let second = try savePreset(model, name: "Other")
    #expect(second.id != first.id && second.rules[0].id != first.rules[0].id)
    #expect(model.document.activePresetID == first.id && model.document.alignmentRequest == request)
    await model.setCurrentPreset(second)?.value
    await model.deletePreset(second)?.value
    #expect(model.document.activePresetID == nil && model.document.presets.count == 1)
    #expect(!model.document.globalEnabled && model.document.alignmentRequest == nil)
    #expect(service.registrations == 1 && service.stops == 1 && service.status == .notRegistered)
    #expect(model.document.presets[0].id == first.id && !model.busy)
}

@Test(.timeLimit(.minutes(1))) @MainActor
func automationSavingEmptyCurrentPresetKeepsItAndWaitsForServiceStopBeforeQuit() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = AutomationUIService(), model = AutomationViewModel(directory: directory, service: service)
    model.refresh(); let current = try savePreset(model), other = try savePreset(model, name: "Other")
    await model.setCurrentPreset(current)?.value
    #expect(model.document.alignmentRequest != nil)
    let backend = AutomationUIBackend()
    var quitReplies = 0
    let library = catalogReadyFixture(AppStore(client: backend, completeDeferredQuit: { quitReplies += 1 }))
    model.connectQuitLifecycle(to: library)
    let gate = AutomationUITestGate(); service.gate = gate
    model.beginPresetEditing(try #require(model.document.activePreset))
    var draft = try #require(model.presetEditor); draft.rules = []
    #expect(draft.isValid)
    let stopping = try #require(model.savePresetDraft(draft))
    while service.stops == 0 { await Task.yield() }
    let saved = try #require(try model.storage.loadRules())
    #expect(saved.activePresetID == current.id && saved.rules.isEmpty && !saved.globalEnabled)
    #expect(saved.presets.map(\.id) == [current.id, other.id] && saved.activePreset?.name == current.name)
    #expect(saved.alignmentRequest == nil && model.presetEditor == nil && model.busy)
    #expect(service.status == .enabled && service.registrations == 1)
    library.requestQuitAfterCurrent(); library.finishDeferredQuit()
    #expect(quitReplies == 0)
    await gate.release(); await stopping.value
    #expect(service.stops == 1 && service.status == .notRegistered && model.serviceState == .notRegistered)
    #expect(!model.busy && model.failure == nil && quitReplies == 1)
    #expect(await backend.calls.isEmpty)
}

@Test @MainActor func automationSavingEmptyInactivePresetPreservesCurrentAutomation() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = AutomationUIService(), model = AutomationViewModel(directory: directory, service: service)
    model.refresh(); let current = try savePreset(model), inactive = try savePreset(model, name: "Inactive")
    await model.setCurrentPreset(current)?.value
    let request = try #require(model.document.alignmentRequest)
    let currentRules = model.document.rules
    model.beginPresetEditing(inactive)
    var draft = try #require(model.presetEditor); draft.rules = []
    #expect(draft.isValid)
    let saving = model.savePresetDraft(draft)
    #expect(saving == nil)
    let saved = try #require(try model.storage.loadRules())
    #expect(saved.presets.first { $0.id == inactive.id }?.rules.isEmpty == true)
    #expect(saved.activePresetID == current.id && saved.globalEnabled && saved.rules == currentRules)
    #expect(saved.alignmentRequest == request && !model.busy && model.failure == nil)
    #expect(service.stops == 0 && service.registrations == 1 && service.status == .enabled)
}

@Test @MainActor func automationCancellingEmptyCurrentDraftPreservesRulesAndService() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = AutomationUIService(), model = AutomationViewModel(directory: directory, service: service)
    model.refresh(); let current = try savePreset(model)
    await model.setCurrentPreset(current)?.value
    let bytes = try Data(contentsOf: directory.appendingPathComponent("rules.json"))
    model.beginPresetEditing(try #require(model.document.activePreset))
    var cancelled = try #require(model.presetEditor); cancelled.rules = []
    #expect(cancelled.isValid)
    model.hasUnsavedPresetChanges = true
    model.dismissPresetEditor()
    #expect(model.savePresetDraft(cancelled) == nil)
    #expect(try Data(contentsOf: directory.appendingPathComponent("rules.json")) == bytes)
    #expect(model.document.globalEnabled && model.document.activePresetID == current.id && model.document.rules.count == 1)
    #expect(!model.hasUnsavedChanges && !model.hasPresentedEditor && !model.busy)
    #expect(service.stops == 0 && service.registrations == 1 && service.status == .enabled)
}

@Test @MainActor func automationCreatesEmptyPresetWithoutStartingOrSelectingIt() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = AutomationUIService(), model = AutomationViewModel(directory: directory, service: service)
    model.refresh(); model.beginPresetCreation()
    var draft = try #require(model.presetEditor); draft.name = "Empty preset"; draft.rules = []
    #expect(draft.isValid)
    let saving = model.savePresetDraft(draft)
    #expect(saving == nil)
    let saved = try #require(try model.storage.loadRules())
    #expect(saved.presets.count == 1 && saved.presets[0].name == "Empty preset" && saved.presets[0].rules.isEmpty)
    #expect(saved.activePresetID == nil && !saved.globalEnabled && saved.alignmentRequest == nil)
    #expect(service.registrations == 0 && service.stops == 0 && model.failure == nil)
}

@Test @MainActor func automationRejectsIncompleteDraftWithoutCreatingState() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let model = AutomationViewModel(directory: directory, service: AutomationUIService())
    model.refresh(); model.beginPresetCreation()
    let draft = try #require(model.presetEditor)
    model.savePresetDraft(draft)
    #expect(model.failure != nil && model.presetEditor != nil)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
}

@Test @MainActor func automationInlineLocationStateSurvivesRefreshUntilExplicitCancel() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = AutomationViewModel(directory: directory, service: AutomationUIService())
    model.refresh()
    let state = model.locationFormState
    #expect(!FileManager.default.fileExists(atPath: directory.path))
    #expect(model.beginLocationEditing(state.draft))
    state.latitudeText = "-"; state.manualTouched = true
    model.hasUnsavedLocationChanges = true
    model.refresh(); model.refreshStatus()
    #expect(model.locationFormState === state)
    #expect(model.locationFormState.latitudeText == "-" && model.hasUnsavedChanges)
    model.dismissLocationEditor()
    #expect(model.locationFormState !== state)
    #expect(model.locationFormState.latitudeText.isEmpty && !model.hasUnsavedChanges)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
}

@Test @MainActor func automationExplicitEnableAndApprovalRetryControlService() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = AutomationUIService()
    let controlled = AutomationViewModel(directory: directory, service: service)
    controlled.refresh(); let preset = try savePreset(controlled)
    try seedCurrentPreset(controlled, preset: preset)
    service.requiresApproval = true
    await controlled.setEnabled(true)?.value
    #expect(!controlled.document.globalEnabled && controlled.serviceState == .requiresApproval)
    service.requiresApproval = false; service.status = .enabled
    await controlled.setEnabled(true)?.value
    #expect(controlled.document.globalEnabled && service.stops == 1 && service.registrations == 2)
    await controlled.setEnabled(false)?.value
    #expect(!controlled.document.globalEnabled && service.stops == 2)
}

@Test @MainActor func automationDamagedRulesStillStopWithoutOverwriting() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("rules.json"), damaged = Data("synthetic damage".utf8)
    try damaged.write(to: file)
    let service = AutomationUIService(); service.status = .enabled
    let model = AutomationViewModel(directory: directory, service: service)
    model.refresh(); await model.setEnabled(false)?.value
    #expect(service.stops == 1 && !model.loaded)
    #expect(try Data(contentsOf: file) == damaged)
}

@Test @MainActor func automationReadOnlyStatusOffersExplicitRetryWithoutRestartingByItself() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = AutomationUIService()
    let model = AutomationViewModel(directory: directory, service: service)
    model.refresh(); let preset = try savePreset(model)
    try seedCurrentPreset(model, preset: preset)
    #expect(!model.offersBackgroundRetry && model.retryBackgroundService() == nil)
    await model.setEnabled(true)?.value
    model.document.activatedAt = Date().addingTimeInterval(-10)
    model.refreshStatus()
    #expect(model.offersBackgroundRetry)
    #expect(service.registrations == 1 && service.stops == 0)
    await model.retryBackgroundService()?.value
    #expect(service.registrations == 2 && service.stops == 1)
    model.document.globalEnabled = false
    #expect(!model.offersBackgroundRetry)
}

@Test @MainActor func automationLocationFormRequestsOnlyExplicitlyAndAlwaysOffersManualEntry() async throws {
    let provider = AutomationUIProvider()
    let form = AutomationLocationFormModel(provider: provider)
    #expect(provider.requests == 0 && form.manualEntryAllowed)
    form.request(); while form.busy { await Task.yield() }
    #expect(provider.requests == 1 && form.manualEntryAllowed && form.error != nil)
    provider.result = .fix(AutomationLocationFix(latitude: 31.2, longitude: 121.5, timestamp: Date(),
        horizontalAccuracy: 1000, systemTimeZoneID: TimeZone.current.identifier))
    form.request(); while form.busy { await Task.yield() }
    #expect(form.coordinate != nil && form.manualEntryAllowed && form.updatedAt != nil)
    form.cancel(); #expect(provider.cancellations == 1)
}

@Test @MainActor func automationNextTimeRequiresAConfirmedRunningCurrentPreset() async throws {
    let model = AutomationViewModel(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), service: AutomationUIService())
    let rule = AutomationRule(trigger: .daily(hour: 9, minute: 0), targetID: automationFixtureID)
    let current = AutomationPreset(name: "Current", rules: [rule])
    model.document = AutomationDocument(presets: [current], activePresetID: current.id)
    #expect(model.nextDescriptions()[rule.id] == nil)
    model.document.globalEnabled = true; model.serviceState = .enabled
    #expect(model.nextDescriptions()[rule.id] == nil)
    model.agentRunning = true
    _ = model.nextDescriptions()
    await model.waitForNextDescriptions()
    #expect(model.nextDescriptions()[rule.id] != nil)
    model.document.activePresetID = nil
    #expect(model.nextDescriptions().isEmpty)
}

@MainActor private func automationLayoutRaster(_ host: NSView) throws -> NSBitmapImageRep {
    host.layoutSubtreeIfNeeded()
    let scale = host.window?.backingScaleFactor ?? 1
    let width = max(1, Int(ceil(host.bounds.width * scale))), height = max(1, Int(ceil(host.bounds.height * scale)))
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32))
    let pixels = try #require(bitmap.bitmapData)
    pixels.initialize(repeating: 0, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
    let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
    NSGraphicsContext.saveGraphicsState(); defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    context.cgContext.scaleBy(x: scale, y: scale)
    host.displayIgnoringOpacity(host.bounds, in: context)
    return bitmap
}

@MainActor private func automationLayoutWithVisibleThumbnail(_ host: NSView) async throws -> NSBitmapImageRep {
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while ContinuousClock.now < deadline {
        let bitmap = try automationLayoutRaster(host), bytes = try #require(bitmap.bitmapData)
        var colored = 0
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 4) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 4) {
                let offset = y * bitmap.bytesPerRow + x * 4
                if bytes[offset] > 190 && bytes[offset + 1] < 70 && bytes[offset + 2] > 190 { colored += 1 }
            }
        }
        // A sidebar or empty hosting shell cannot satisfy this synthetic
        // row-thumbnail marker. This is not a text/AX availability heuristic.
        if colored > 20 { return bitmap }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw BackendFailure(code: "test_layout", message: "The actual automation content did not render its synthetic thumbnail")
}

@MainActor private func automationLayoutSnapshot(_ bitmap: NSBitmapImageRep, name: String) throws {
    guard let directory = ProcessInfo.processInfo.environment["PHONTO_UI_SNAPSHOT_DIRECTORY"] else { return }
    let destination = URL(fileURLWithPath: directory).appendingPathComponent("\(AppLanguage.current.rawValue)-\(name).png")
    try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    try #require(bitmap.representation(using: .png, properties: [:])).write(to: destination)
}

@MainActor private final class AutomationLayoutFrame { var value = CGRect.zero }

@Test @MainActor func automationOverviewAndFullEditorFitNativeSizes() async throws {
    LayoutTestSupport.prepareApplication()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = AutomationViewModel(directory: directory, service: AutomationUIService())
    model.refresh()
    let names = [String("Morning mountain — sunrise, afternoon clouds, and evening light across the valley".prefix(80)),
                 String(repeating: "日出后的山林与日落后的城市灯光", count: 3), "Light and Dark"]
    for name in names { _ = try savePreset(model, name: name) }
    try seedCurrentPreset(model, preset: model.document.presets[0])
    let thumbnail = directory.appendingPathComponent("synthetic-layout.png")
    let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 20,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 128, bitsPerPixel: 32))
    let pixels = try #require(image.bitmapData)
    for index in stride(from: 0, to: image.bytesPerRow * image.pixelsHigh, by: 4) {
        pixels[index] = 255; pixels[index + 1] = 0; pixels[index + 2] = 255; pixels[index + 3] = 255
    }
    try #require(image.representation(using: .png, properties: [:])).write(to: thumbnail)
    let library = catalogReadyFixture(AppStore(client: AutomationUIBackend())); library.items = [try automationFixtureItem(thumbnail: thumbnail.path)]
    library.supportsActivation = true; library.backendState = "ready"; library.page = .automation
    for enabled in [false, true] {
        model.document.globalEnabled = enabled
        model.serviceState = enabled ? .enabled : .notRegistered
        model.agentRunning = enabled
        for size in [CGSize(width: 860, height: 580), CGSize(width: 1120, height: 760)] {
            let measured = AutomationLayoutFrame()
            let (host, window) = LayoutTestSupport.mount(ContentView(store: library, automation: model, loadAutomationOnAppear: false)
                .environment(\.locale, AppLanguage.current.locale)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("automation-layout-test")) }
                    action: { measured.value = $0 }
                .coordinateSpace(name: "automation-layout-test"), size: size)
            defer { LayoutTestSupport.unmount(window) }
            // Native toolbar installation can resize the hidden fixture after
            // mounting. Apply the viewport after the first real-content pass.
            _ = try await automationLayoutWithVisibleThumbnail(host)
            window.setContentSize(size)
            try await Task.sleep(for: .milliseconds(20))
            let bitmap = try await automationLayoutWithVisibleThumbnail(host)
            let geometry = "root=\(measured.value), host.bounds=\(host.bounds), host.frame=\(host.frame), window.frame=\(window.frame), contentLayoutRect=\(window.contentLayoutRect), safeAreaInsets=\(host.safeAreaInsets)"
            #expect(abs(host.bounds.width - size.width) < 1 && abs(host.bounds.height - size.height) < 1,
                Comment(rawValue: geometry))
            #expect(measured.value.width > 0 && measured.value.height > 0)
            #expect(measured.value.minX >= -1 && measured.value.minY >= -1)
            #expect(measured.value.maxX <= host.bounds.width + 1, Comment(rawValue: geometry))
            #expect(measured.value.maxY <= host.bounds.height + 1, Comment(rawValue: geometry))
            #expect(host.fittingSize.width <= size.width + 1 && host.fittingSize.height <= size.height + 1)
            try automationLayoutSnapshot(bitmap, name: "automation-overview-\(enabled ? "on" : "off")-\(Int(size.width))")
        }
    }
    model.beginPresetEditing(model.document.presets[0])
    let draft = try #require(model.presetEditor)
    for size in [CGSize(width: 700, height: 560), CGSize(width: 760, height: 680)] {
        let measured = AutomationLayoutFrame()
        let (host, window) = LayoutTestSupport.mount(AutomationPresetEditor(draft: draft, items: library.items,
            save: { _ in }, cancel: {}).environment(\.locale, AppLanguage.current.locale)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("automation-layout-test")) }
                action: { measured.value = $0 }
            .coordinateSpace(name: "automation-layout-test"), size: size)
        defer { LayoutTestSupport.unmount(window) }
        window.setContentSize(size)
        let bitmap = try await automationLayoutWithVisibleThumbnail(host)
        #expect(measured.value.width > 0 && measured.value.height > 0)
        #expect(measured.value.minX >= -1 && measured.value.minY >= -1)
        #expect(measured.value.maxX <= size.width + 1 && measured.value.maxY <= size.height + 1)
        #expect(host.fittingSize.width <= size.width + 1 && host.fittingSize.height <= size.height + 1)
        try automationLayoutSnapshot(bitmap, name: "automation-full-editor-\(Int(size.width))")
    }
}


@Test(arguments: ["preset", "location"]) @MainActor
func automationUnsavedDraftCanCancelQuitOrBeExplicitlyDiscarded(editor: String) {
    _ = NSApplication.shared
    let model = AutomationViewModel(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), service: AutomationUIService())
    let store = catalogReadyFixture(AppStore(client: AutomationUIBackend()))
    let delegate = PhontoAppDelegate(); delegate.store = store; delegate.automation = model
    if editor == "preset" {
        model.presetEditor = AutomationPresetDraft(name: "Draft", mode: .create)
        model.hasUnsavedPresetChanges = true
    } else {
        model.locationEditor = AutomationLocationDraft()
        model.hasUnsavedLocationChanges = true
    }
    delegate.quitAlertResponse = { _ in .alertSecondButtonReturn }
    #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
    #expect(model.hasPresentedEditor && model.hasUnsavedChanges)
    delegate.quitAlertResponse = { _ in .alertFirstButtonReturn }
    #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateNow)
    #expect(!model.hasPresentedEditor && !model.hasUnsavedChanges)
}

@Test @MainActor func automationOverviewUsesConsumedSolarEventsAndOnlyShowsTheNextWinningRule() async throws {
    let now = Date(timeIntervalSince1970: 1_792_195_200)
    let model = AutomationViewModel(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
        service: AutomationUIService(), presentationNow: { now })
    let baseline = now.addingTimeInterval(-86400)
    let rule = AutomationRule(trigger: .solarAltitude(degrees: -0.833, direction: .falling), targetID: automationFixtureID, activatedAt: baseline)
    let preset = AutomationPreset(name: "Solar", rules: [rule])
    let location = AutomationLocation(latitude: 0, longitude: 0, timeZoneIdentifier: TimeZone.current.identifier)
    model.document = AutomationDocument(globalEnabled: true, activatedAt: baseline, location: location,
                                        presets: [preset], activePresetID: preset.id)
    model.serviceState = .enabled; model.agentRunning = true
    let scheduler = AutomationScheduler(timeZone: .current)
    let first = try #require(scheduler.nextOccurrence(document: model.document, after: now))
    let consumed = try #require(first.solarEventID)
    model.runtime = AutomationRuntime(consumedSolarIDs: [consumed])
    let next = try #require(scheduler.nextOccurrence(document: model.document, after: now, consumedSolarIDs: [consumed]))
    #expect(next.solarEventID != first.solarEventID)
    let expected = L10n.format("automation.next_short", next.scheduledAt.formatted(Date.FormatStyle(date: .abbreviated,
        time: .shortened, locale: AppLanguage.current.locale)))
    _ = model.nextDescriptions(now: now)
    await model.waitForNextDescriptions()
    #expect(model.nextDescriptions(now: now)[rule.id] == expected)
    let firstDaily = AutomationRule(trigger: .daily(hour: 9, minute: 0), targetID: automationFixtureID, activatedAt: baseline)
    let secondDaily = AutomationRule(trigger: firstDaily.trigger, targetID: automationFixtureID, activatedAt: baseline)
    model.document.rules = [firstDaily, secondDaily]
    _ = model.nextDescriptions(now: now)
    await model.waitForNextDescriptions()
    #expect(model.nextDescriptions(now: now)[firstDaily.id] != nil)
    #expect(model.nextDescriptions(now: now)[secondDaily.id] == nil)
}


@Test @MainActor func automationEditorMarksOldZoneAndExpiredEvidenceWithoutRebindingIt() {
    let now = Date(timeIntervalSince1970: 1_792_195_200), zone = TimeZone(identifier: "Asia/Shanghai")!
    let previous = AutomationLocation(latitude: 32, longitude: -117, timeZoneIdentifier: "America/Los_Angeles",
        capturedAt: now, source: .oneTime)
    #expect(AutomationLocationFormModel.snapshotIssue(previous, automatic: false, now: now, timeZone: zone) == .timeZoneChanged)
    #expect(AutomationLocationFormModel.snapshotIssue(previous, automatic: true, now: now, timeZone: zone) == .timeZoneChanged)
    let expired = AutomationLocation(latitude: 31, longitude: 121, timeZoneIdentifier: zone.identifier,
        capturedAt: now.addingTimeInterval(-86401), source: .oneTime)
    #expect(AutomationLocationFormModel.snapshotIssue(expired, automatic: true, now: now, timeZone: zone) == .expired)
    #expect(AutomationLocationFormModel.snapshotIssue(expired, automatic: false, now: now, timeZone: zone) == nil)
    #expect(previous.timeZoneIdentifier == "America/Los_Angeles")
}

@Test func automationRuleDraftValidatesOnlyTheSelectedTrigger() {
    var draft = AutomationRuleDraft()
    draft.targetID = automationFixtureID
    draft.kind = .solar; draft.solarAltitudeDegrees = .nan
    #expect(draft.rule == nil)
    draft.kind = .daily
    #expect(draft.rule?.trigger == .daily(hour: 9, minute: 0))
    draft.hour = 24; draft.minute = -1
    #expect(draft.rule == nil)
    draft.kind = .appearance
    #expect(draft.rule?.trigger == .appearance(.dark))
    draft.kind = .solar; draft.solarAltitudeDegrees = -90
    #expect(draft.rule?.trigger == .solarAltitude(degrees: -90, direction: .falling))
    draft.targetID = "invalid"
    #expect(draft.rule == nil)
}

@Test(.timeLimit(.minutes(1))) @MainActor func manualLocationFieldsStayDisabledThroughOneTimeRetry() async {
    let provider = AutomationUIProvider()
    let form = AutomationLocationFormModel(provider: provider)
    form.request(); while form.busy { await Task.yield() }
    #expect(form.canEditManualCoordinates)
    let gate = AutomationUITestGate(); provider.gate = gate
    provider.result = .fix(AutomationLocationFix(latitude: 1, longitude: 2, timestamp: Date(),
        horizontalAccuracy: 50, systemTimeZoneID: TimeZone.current.identifier))
    form.request(); while provider.requests < 2 { await Task.yield() }
    #expect(form.busy && form.manualEntryAllowed && !form.canEditManualCoordinates)
    await gate.release(); while form.busy { await Task.yield() }
    #expect(form.coordinate == .init(latitude: 1, longitude: 2) && form.canEditManualCoordinates)
    provider.result = .failed("Synthetic retry failure")
    form.request(); while form.busy { await Task.yield() }
    #expect(form.canEditManualCoordinates)
}

@Test(.timeLimit(.minutes(1))) @MainActor func deferredQuitDrainsServiceAndLibraryInBothCompletionOrders() async throws {
    for enable in [false, true] {
        for libraryFinishesFirst in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let service = AutomationUIService(), serviceGate = AutomationUITestGate(), libraryGate = AutomationUITestGate()
            service.gate = serviceGate
            let model = AutomationViewModel(directory: directory, service: service)
            model.refresh(); let preset = try savePreset(model)
            try seedCurrentPreset(model, preset: preset, enabled: !enable)
            service.status = enable ? .notRegistered : .enabled
            let lifecycle = try #require(model.setEnabled(enable))
            while service.registrations + service.stops == 0 { await Task.yield() }
            let backend = AutomationUIBackend(installGate: libraryGate)
            var replies = 0
            let library = catalogReadyFixture(AppStore(client: backend, completeDeferredQuit: { replies += 1 }))
            let draft = VideoDraft(url: URL(fileURLWithPath: "/synthetic/source.mov"), duration: 4, width: 1920, height: 1080)
            library.queue.append(ImportJob(draft: draft, variantID: automationFixtureID))
            let writer = try #require(library.runQueue())
            while await backend.calls.isEmpty { await Task.yield() }
            let delegate = PhontoAppDelegate(); delegate.store = library; delegate.automation = model
            delegate.quitAlertResponse = { _ in .alertFirstButtonReturn }
            #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
            #expect(library.quitPending && replies == 0)
            if libraryFinishesFirst {
                await libraryGate.release(); await writer.value
                #expect(!library.operationActive && model.busy && replies == 0)
                await serviceGate.release(); await lifecycle.value
            } else {
                await serviceGate.release(); await lifecycle.value
                #expect(library.operationActive && !model.busy && replies == 0)
                #expect(model.setEnabled(!enable) == nil)
                await libraryGate.release(); await writer.value
            }
            #expect(replies == 1 && !library.operationActive && !model.busy)
            library.finishDeferredQuit()
            #expect(replies == 1)
            #expect(await backend.calls == ["install", "list"])
        }
    }
}

@Test @MainActor func nextDescriptionsShareOneCalculationAndInvalidateEverySchedulingInput() async throws {
    let probe = AutomationNextTestProbe()
    let clock = AutomationNextTestClock(Date(timeIntervalSince1970: 1_792_195_200))
    let model = AutomationViewModel(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
        service: AutomationUIService(), nextOccurrence: { request in
            await probe.calculate(request, enteredOnMainThread: (pthread_main_np() != 0))
        }, presentationNow: clock.now)
    let now = clock.now(), baseline = now.addingTimeInterval(-86400)
    let rules = (0..<128).map { _ in AutomationRule(trigger: .daily(hour: 9, minute: 0),
        targetID: automationFixtureID, activatedAt: baseline) }
    let preset = AutomationPreset(name: "Current", rules: rules)
    model.document = AutomationDocument(globalEnabled: true, activatedAt: baseline, presets: [preset], activePresetID: preset.id)
    model.serviceState = .enabled; model.agentRunning = true
    _ = model.nextDescriptions(now: now)
    await model.waitForNextDescriptions()
    let descriptions = model.nextDescriptions(now: now)
    #expect(descriptions.count == 1 && descriptions[rules[0].id] != nil)
    #expect(await probe.calls == 1)
    for rule in rules { #expect(model.nextDescriptions(now: now)[rule.id] == descriptions[rule.id]) }
    #expect(await probe.calls == 1)
    model.document.rules.swapAt(0, 1)
    _ = model.nextDescriptions(now: now)
    await model.waitForNextDescriptions()
    #expect(model.nextDescriptions(now: now)[rules[1].id] != nil)
    #expect(await probe.calls == 2)
    // Histories, location status and consumed solar IDs cannot alter daily rules.
    model.runtime = AutomationRuntime(consumedSolarIDs: ["consumed-event"])
    _ = model.nextDescriptions(now: now); #expect(await probe.calls == 2)
    model.runtime?.locationState.status = .denied
    _ = model.nextDescriptions(now: now); #expect(await probe.calls == 2)
    clock.advance(1)
    _ = model.nextDescriptions(); #expect(await probe.calls == 2)
    let otherZone = try #require(TimeZone(identifier: TimeZone.current.identifier == "UTC" ? "Asia/Shanghai" : "UTC"))
    _ = model.nextDescriptions(timeZone: otherZone)
    await model.waitForNextDescriptions()
    #expect(await probe.calls == 3)
    model.agentUnavailable = true
    #expect(model.nextDescriptions().isEmpty)
    #expect(await probe.calls == 3)
    model.agentUnavailable = false
    _ = model.nextDescriptions()
    await model.waitForNextDescriptions()
    #expect(await probe.calls == 4)
    model.runtime?.failureMessage = "Synthetic failure"
    #expect(model.nextDescriptions().isEmpty)
    #expect(await probe.calls == 4)
    model.runtime?.failureMessage = nil; model.serviceState = .notRegistered
    #expect(model.nextDescriptions().isEmpty)
    #expect(await probe.calls == 4)
    model.serviceState = .enabled
    _ = model.nextDescriptions()
    await model.waitForNextDescriptions()
    #expect(await probe.calls == 5)
    #expect(await probe.mainThreadCalls == 0)
}

@Test(.timeLimit(.minutes(1))) @MainActor func deferredQuitWaitsForServiceWithoutALibraryWriter() async throws {
    let service = AutomationUIService(), gate = AutomationUITestGate(); service.gate = gate
    let model = AutomationViewModel(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
        service: service)
    let lifecycle = try #require(model.setEnabled(false))
    while service.stops == 0 { await Task.yield() }
    var replies = 0
    let library = catalogReadyFixture(AppStore(client: AutomationUIBackend(), completeDeferredQuit: { replies += 1 }))
    let delegate = PhontoAppDelegate(); delegate.store = library; delegate.automation = model
    delegate.quitAlertResponse = { _ in .alertFirstButtonReturn }
    #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
    #expect(library.quitPending && !library.operationActive && replies == 0)
    await gate.release(); await lifecycle.value
    #expect(replies == 1 && !model.busy)
}

@Test @MainActor func presetActionHonorsMissingTargetLikeMasterSwitch() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = AutomationUIService()
    let library = catalogReadyFixture(AppStore(client: AutomationUIBackend()))
    library.supportsActivation = true
    let model = AutomationViewModel(directory: directory, service: service)
    model.refresh()
    let preset = try savePreset(model)
    let before = model.document
    #expect(model.enableBlocker(library: library, preset: preset) != nil)
    #expect(model.setCurrentPreset(preset, in: library) == nil)
    #expect(model.document == before && service.registrations == 0)
}

@Test @MainActor func simultaneousGlobalFailuresPreserveTheCompactWindowAndSidebar() async throws {
    LayoutTestSupport.prepareApplication()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = AutomationViewModel(directory: directory, service: AutomationUIService())
    model.refresh()
    for name in ["Morning light", "Afternoon clouds", "Evening glow"] { _ = try savePreset(model, name: name) }
    try seedCurrentPreset(model, preset: model.document.presets[0])
    let library = AppStore(client: AutomationUIBackend())
    library.items = [try automationFixtureItem()]
    library.backendState = "unavailable"
    let message = String(repeating: "The operation could not continue. This is a synthetic diagnostic with a long path. ", count: 24)
    library.libraryRefreshFailure = BackendFailure(code: "library_refresh_failed", message: message)
    for i in 0..<20 {
        var draft = VideoDraft(url: URL(fileURLWithPath: "/tmp/layout-only-\(i).mov"),
                               duration: 60, width: 960, height: 540, nominalFps: 24)
        draft.name = "Same source"
        draft.processing = .init(interpolateFps: 120, superResolution: i.isMultiple(of: 2) ? .double : .fastDouble, quality: .high)
        var job = ImportJob(draft: draft, variantID: "id-\(i)")
        if i == 0 { job.status = .failed("Synthetic failure"); job.stage = "Synthetic failure" }
        library.queue.jobs.append(job)
    }
    library.queue.paused = true
    func tables(_ root: NSView) -> [NSTableView] {
        var results = (root as? NSTableView).map { [$0] } ?? []
        for child in root.subviews { results += tables(child) }
        return results
    }
    let size = CGSize(width: 860, height: 580)
    model.libraryLocationWarning = L10n.text("automation.location_no_cache")
    for page in [LibraryPage.automation, .queue, .wallpapers] {
        for count in [1, 2] {
            library.page = page
            library.failure = count == 2 ? BackendFailure(code: "validation_failed", message: message) : nil
            library.refreshDetailsExpanded = true
            library.failureDetailsExpanded = count == 2
            let (host, window) = LayoutTestSupport.mount(
                ContentView(store: library, automation: model, loadAutomationOnAppear: false)
                    .environment(\.locale, AppLanguage.current.locale), size: size)
            defer { LayoutTestSupport.unmount(window) }
            for iteration in 0..<6 {
                if iteration == 2 { window.setContentSize(size) }
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(18))
            }
            let tables = tables(host)
            let sidebar = try #require(tables.first(where: { $0.numberOfRows == 3 })?.enclosingScrollView)
            let rect = host.convert(sidebar.bounds, from: sidebar)
            #expect(rect.minY >= -1 && rect.maxY <= host.bounds.maxY + 1)
            if page == .queue {
                let queue = try #require(tables.first(where: { $0.numberOfRows == 20 })?.enclosingScrollView)
                #expect(queue.bounds.height >= 120)
            }
            try LayoutTestSupport.snapshot(host, name: "compact-\(page)-\(count)")
        }
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func visibleLibraryTracksTerminalAgentResultsButIgnoresHeartbeatWrites() async throws {
    let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = AutomationViewModel(directory: directory, service: AutomationUIService())
    var checkpoint = try model.storage.saveRuntime(AutomationRuntime(), expectedRevision: nil)
    let backend = AutomationUIBackend()
    let library = catalogReadyFixture(AppStore(client: backend))
    var ready = false
    let task = Task { await model.observeVisibleLibrary(library) { ready = true } }
    defer { task.cancel() }
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !ready && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    try #require(ready)
    checkpoint.lastCheckedAt = Date()
    checkpoint = try model.storage.saveRuntime(checkpoint, expectedRevision: checkpoint.revision)
    try await Task.sleep(for: .milliseconds(80))
    #expect(await backend.listCount == 0)
    let trigger = AutomationOccurrence(ruleID: UUID(), targetID: automationFixtureID, scheduledAt: Date(), ruleIndex: 0)
    checkpoint.recentResults = [AutomationExecutionResult(occurrence: trigger, outcome: .applied)]
    _ = try model.storage.saveRuntime(checkpoint, expectedRevision: checkpoint.revision)
    while await backend.listCount == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    task.cancel()
    await task.value
    #expect(await backend.calls == ["list"])
    #expect(try model.storage.loadRules() == nil)
}
