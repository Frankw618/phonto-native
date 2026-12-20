import Foundation
import SwiftUI
import Testing
import PhontoCore
@testable import PhontoManager

private func toolsItem(_ index: Int) throws -> WallpaperItem {
    let id = String(format: "10000000-0000-5000-8000-%012d", index)
    let json: [String: Any] = [
        "id": id, "name": "Coastal dusk \(index)", "resource_state": "ready", "can_delete": true,
        "video_path": "/synthetic/\(index).mov", "thumbnail_path": "/synthetic/\(index).png",
        "selection": "not_selected", "protection_state": "protected", "durable_bytes": 1000,
        "storage": ["video_bytes": 950, "thumbnail_bytes": 50, "reclaimable_bytes": 1000],
        "processing": ["version": 2, "source_duration_seconds": 6.0, "edit": [
            "start_us": 1_000_000, "end_us": 4_000_000, "speed_num": 3, "speed_den": 2, "tidy": true,
            "interpolate_fps": 120, "output": ["super_resolution": "quality-2x", "quality": "high"]]]
    ]
    return try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: json))
}

@Test @MainActor func libraryToolsSaveCollectionsAndPresetsWithoutCatalogMutation() throws {
    let suite = "local.fixture.Phonto.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let items = try [toolsItem(1), toolsItem(2)]
    let store = AppStore(preferences: defaults)
    store.items = items
    let id = items[0].id
    store.organization.favorite(id)
    let created = store.organization.saveCollection(" Travel ", including: id)
    let duplicate = store.organization.saveCollection("travel")
    #expect(created && !duplicate)
    store.organization.savePreset("4K", processing: .init(interpolateFps: 120, superResolution: .double))
    store.organization.savePreset("60", processing: .init(interpolateFps: 60))
    store.organization.savePreset("240", processing: .init(interpolateFps: 240, quality: .extreme))
    #expect(store.organization.presets.count == 3)
    store.libraryFilter = .collection(try #require(store.organization.collections.first?.id))
    #expect(store.filteredItems == [items[0]] && !store.canBeginReorder)
    store.search = "nonexistent"
    #expect(store.filteredItems.isEmpty)
    store.search = ""
    store.organization.transferMembership(from: id, to: items[1].id)
    store.libraryFilter = .favorites
    #expect(store.filteredItems == items)
    #expect(AppStore(preferences: defaults).organization == store.organization)
    #expect(store.items == items)
    let totals = LibraryStorageTotals(items)
    #expect(totals.playback == 2000 && totals.recovery == 2000 && totals.total == 4000)
}

@Test func newPresetsSurviveOlderLibraryPreferenceUpdates() throws {
    let suite = "local.fixture.Phonto.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var original = LibraryPreferences()
    original.favorite("one")
    original.saveCollection("Travel", including: "one")
    original.savePreset("Smooth", processing: .init(interpolateFps: 60))
    original.savePreset("Legacy", processing: .init(interpolateFps: 120))
    original.savePreset("Extreme", processing: .init(interpolateFps: 240, quality: .extreme))
    original.save(defaults)
    let bytes = try #require(defaults.data(forKey: LibraryPreferences.key))
    var legacy = try PropertyListDecoder().decode(LibraryPreferences.self, from: bytes)
    #expect(legacy.presets.map(\.name) == ["Legacy"])
    #expect(legacy.favorites == original.favorites && legacy.collections == original.collections)
    legacy.favorite("two")
    defaults.set(try PropertyListEncoder().encode(legacy), forKey: LibraryPreferences.key)
    original.favorite("two")
    #expect(LibraryPreferences.read(defaults) == original)

    // An older build cannot see the 60 fps preset when validating a new name.
    var older = legacy
    let saved = older.savePreset("Smooth", processing: .init(interpolateFps: 120))
    try #require(saved)
    defaults.set(try PropertyListEncoder().encode(older), forKey: LibraryPreferences.key)
    var combined = LibraryPreferences.read(defaults)
    let duplicates = combined.presets.filter { $0.name == "Smooth" }
    try #require(duplicates.count == 2)
    #expect(combined.presetTitle(duplicates[0]).contains("60 fps"))
    #expect(combined.presetTitle(duplicates[1]).contains("120 fps"))
    combined.removePreset(duplicates[1].id)
    #expect(combined.presetTitle(duplicates[0]) == "Smooth")
    #expect(combined == original)

    LibraryPreferences.clear(defaults)
    legacy.savePreset("Plain", processing: .init())
    defaults.set(try PropertyListEncoder().encode(legacy), forKey: LibraryPreferences.key)
    #expect(LibraryPreferences.read(defaults) == legacy)
}

@Test @MainActor func libraryToolsReprocessUsesRecipeAndBatchValidatesAllTargetsFirst() throws {
    let item = try toolsItem(1)
    var a = VideoDraft(url: URL(fileURLWithPath: "/synthetic/source.mov"), duration: 6, width: 1920, height: 1080,
                       resolutionSupport: SuperResolutionSupport(available: [.double], model: .ready))
    try a.restoreProcessing(from: item)
    #expect(a.name == item.name && a.priorWallpaperID == item.id && a.edit == ClipEdit(start: 1, end: 4, speed: 1.5))
    #expect(a.processing == VideoProcessingOptions(interpolateFps: 120, superResolution: .double, quality: .high))
    var b = VideoDraft(url: URL(fileURLWithPath: "/synthetic/short.mov"), duration: 4, width: 100, height: 100)
    #expect(throws: BackendFailure.self) { try b.restoreProcessing(from: item) }
    var managed = VideoDraft(url: URL(fileURLWithPath: try #require(item.videoPath)), duration: 6, width: 640, height: 360)
    #expect(throws: BackendFailure.self) { try managed.restoreProcessing(from: item) }
    let store = AppStore()
    store.editorPresented = true; store.drafts = [a, b]
    let ids = Set([a.id, b.id])
    #expect(!store.applyProcessing(a.processing, to: ids))
    #expect(store.drafts[1].processing == VideoProcessingOptions())
    #expect(store.applyProcessing(.init(interpolateFps: 240, quality: .ultra), to: ids))
    #expect(store.drafts.allSatisfy { $0.processing.quality == .ultra && $0.processing.interpolateFps == 240 })
    #expect(store.drafts[0].edit == a.edit && store.drafts[1].edit == b.edit)
    let extreme = VideoProcessingOptions(interpolateFps: 240, superResolution: .double, quality: .extreme)
    #expect(!store.applyProcessing(extreme, to: ids))
    #expect(store.drafts.allSatisfy { $0.processing.quality == .ultra })
    #expect(store.applyProcessing(extreme, to: [a.id]))
    #expect(store.drafts[0].processing == extreme)

    var old = VideoDraft(url: a.url, duration: 6, width: 640, height: 360, resolutionSupport: a.resolutionSupport)
    try old.restoreProcessing(from: item)
    #expect(old.processing == .init(interpolateFps: 120, quality: .high))
    #expect(old.nativeTrimMessage == L10n.text("reprocess.scale_unavailable"))
    #expect(item.processing?.edit.output?.superResolution == .double)
}

@Test @MainActor func libraryToolsDistinguishFreshCachedExpiredAndDisabledLocation() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let item = try toolsItem(1)
    let solar = AutomationRule(trigger: .solarAltitude(degrees: 0, direction: .rising), targetID: item.id)
    let preset = AutomationPreset(name: "Day", rules: [solar])
    var document = AutomationDocument(globalEnabled: true, presets: [preset], activePresetID: preset.id)
    document.autoUpdateLocation = true
    var state = AutomationLocationState(status: .unavailable)
    let missing = AutomationViewModel.locationWarning(document: document, state: state, now: now)
    #expect(missing == L10n.text("automation.location_no_cache"))
    state.fix = AutomationLocationFix(latitude: 0, longitude: 0, timestamp: now, horizontalAccuracy: 20,
                                      systemTimeZoneID: TimeZone.current.identifier)
    let valid = AutomationViewModel.locationWarning(document: document, state: state, now: now)
    #expect(valid != nil && valid != missing)
    #expect(AutomationViewModel.locationWarning(document: document, state: state, now: now.addingTimeInterval(86401)) == missing)
    state.status = .ready
    #expect(AutomationViewModel.locationWarning(document: document, state: state, now: now) == nil)
    state.status = .denied; document.globalEnabled = false
    #expect(AutomationViewModel.locationWarning(document: document, state: state, now: now) == nil)
    let event = AutomationOccurrence(ruleID: solar.id, targetID: item.id, scheduledAt: now, ruleIndex: 0, alignmentRequestID: UUID())
    #expect(SwitchingHistory.reason(event, in: document) == L10n.text("history.alignment"))
}

@Test @MainActor func libraryToolsCompactOrganizationPanels() async throws {
    LayoutTestSupport.prepareApplication()
    let store = AppStore()
    store.items = try (0..<18).map(toolsItem)
    store.collectionItem = store.items.first
    store.organization.saveCollection("Mountain and late afternoon scenery", including: store.items[0].id)
    store.organization.saveCollection("海边夜景")
    let manager = LayoutTestSupport.mount(CollectionManager(store: store)
        .background(Color(nsColor: .windowBackgroundColor)), size: CGSize(width: 490, height: 430))
    defer { LayoutTestSupport.unmount(manager.window) }
    try await Task.sleep(for: .milliseconds(90))
    manager.host.layoutSubtreeIfNeeded()
    #expect(manager.host.fittingSize.width <= 492 && manager.host.fittingSize.height <= 432)
    try LayoutTestSupport.snapshot(manager.host, name: "collections")
}

@Test @MainActor func libraryToolsCompactHistoryDetailsQueueAndFilters() async throws {
    LayoutTestSupport.prepareApplication()
    let store = AppStore()
    store.items = try (1...20).map(toolsItem)
    store.catalogCompatibility = try JSONDecoder().decode(CatalogCompatibility.self, from:
        Data(#"{"state":"compatible","local_version":3,"system_version":3,"can_upgrade":false}"#.utf8))
    let item = store.items[0]
    store.organization.favorite(item.id)
    store.organization.saveCollection("Pacific · " + String(repeating: "W", count: 40), including: item.id)
    store.libraryFilter = .collection(try #require(store.organization.collections.first?.id))
    let switcher = AutomationViewModel()
    let trigger = AutomationRule(trigger: .daily(hour: 16, minute: 30), targetID: item.id,
                                 activatedAt: Date(timeIntervalSince1970: 1_600_000_000))
    let preset = AutomationPreset(name: "Daylight", rules: [trigger])
    switcher.document = AutomationDocument(globalEnabled: true, presets: [preset], activePresetID: preset.id)
    let outcomes: [AutomationOutcome] = [.applied, .skipped, .failed, .uncertain]
    var records: [AutomationExecutionResult] = []
    for n in 0..<20 {
        let instant = Date(timeIntervalSince1970: 1_760_000_000 + Double(n * 3600))
        let occurrence = AutomationOccurrence(ruleID: trigger.id, targetID: item.id, scheduledAt: instant, ruleIndex: 0,
                                              alignmentRequestID: n.isMultiple(of: 2) ? UUID() : nil)
        records.append(AutomationExecutionResult(occurrence: occurrence, outcome: outcomes[n % 4],
                                                 completedAt: instant, message: n % 4 > 1 ? "Synthetic outcome" : nil))
    }
    switcher.runtime = AutomationRuntime(recentResults: records)
    let history = LayoutTestSupport.mount(SwitchingHistory(model: switcher, library: store)
        .background(Color(nsColor: .windowBackgroundColor)), size: CGSize(width: 600, height: 475))
    defer { LayoutTestSupport.unmount(history.window) }
    try await Task.sleep(for: .milliseconds(80))
    history.host.layoutSubtreeIfNeeded()
    #expect(history.host.fittingSize.width <= 602 && history.host.fittingSize.height <= 477)
    try LayoutTestSupport.snapshot(history.host, name: "switching-history")
    let breakdown = LayoutTestSupport.mount(StorageBreakdown(items: store.items)
        .padding().background(Color(nsColor: .windowBackgroundColor)), size: CGSize(width: 480, height: 195))
    defer { LayoutTestSupport.unmount(breakdown.window) }
    try await Task.sleep(for: .milliseconds(80))
    breakdown.host.layoutSubtreeIfNeeded()
    #expect(breakdown.host.fittingSize.width <= 482)
    try LayoutTestSupport.snapshot(breakdown.host, name: "storage-inventory")
    let library = LayoutTestSupport.mount(LibraryView(store: store)
        .background(Color(nsColor: .windowBackgroundColor)), size: CGSize(width: 650, height: 500))
    defer { LayoutTestSupport.unmount(library.window) }
    try await Task.sleep(for: .milliseconds(80))
    library.host.layoutSubtreeIfNeeded()
    #expect(library.host.fittingSize.width <= 652)
    try LayoutTestSupport.snapshot(library.host, name: "filtered-favorites")
    store.libraryFilter = .all
    for index in 1...4 {
        var video = VideoDraft(url: URL(fileURLWithPath: "/fixture/screen-\(index).mov"), duration: 24, width: 1920,
                               height: 1080, nominalFps: 24, sourceToken: UUID().uuidString)
        video.processing = .init(interpolateFps: 240, superResolution: .double, quality: .high)
        video.priorWallpaperID = item.id
        store.queue.append(.init(draft: video, variantID: store.items[index].id))
    }
    let firstValue = store.queue.beginNext()
    let first = try #require(firstValue)
    store.queue.finish(id: first.id)
    let secondValue = store.queue.beginNext()
    let second = try #require(secondValue)
    store.queue.progress(id: second.id, stage: L10n.text("ui.stage.transcoding"), fraction: 0.35, phase: "transcoding", now: 10)
    store.queue.progress(id: second.id, stage: L10n.text("ui.stage.transcoding"), fraction: 0.45, phase: "transcoding", now: 75)
    let queue = LayoutTestSupport.mount(QueueView(store: store)
        .background(Color(nsColor: .windowBackgroundColor)), size: CGSize(width: 650, height: 520))
    defer { LayoutTestSupport.unmount(queue.window) }
    try await Task.sleep(for: .milliseconds(80))
    queue.host.layoutSubtreeIfNeeded()
    #expect(queue.host.fittingSize.width <= 652)
    try LayoutTestSupport.snapshot(queue.host, name: "replacement-queue")
}

@Test @MainActor func switchingHistoryUsesSelectedLanguageForMonthAndTime() {
    let sample = Date(timeIntervalSince1970: 1_760_000_000)
    let english = SwitchingHistory.completionTime(sample, language: .english)
    let chinese = SwitchingHistory.completionTime(sample, language: .simplifiedChinese)
    #expect(english.contains("Oct") && !english.contains("月"))
    #expect(chinese.contains("月") && !chinese.contains("Oct"))
}
