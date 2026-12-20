import Darwin
import AppKit
import Foundation
import SwiftUI
import Testing
import PhontoCore
@testable import PhontoManager

private let deletionTarget = "AAAAAAAA-0000-5000-8000-000000000001"
private let deletionReplacement = "BBBBBBBB-0000-5000-8000-000000000002"
private let deletionOther = "CCCCCCCC-0000-5000-8000-000000000003"
private let deletionInstant = Date(timeIntervalSince1970: 1_792_300_000)

private func deletionItem(_ id: String = deletionTarget, selected: Bool = false,
                          resource: String = "ready", ownershipChanged: Bool = false,
                          video: Bool = true, canDelete: Bool? = nil, name: String? = nil) throws -> WallpaperItem {
    try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: [
        "id": id, "name": name ?? "Synthetic \(id.prefix(8))", "resource_state": resource,
        "selection": selected ? "selected" : "not_selected", "can_delete": canDelete ?? (!selected && resource != "unsafe"),
        "ownership_changed": ownershipChanged, "video_path": video ? "/fixture/managed.mov" as Any : NSNull(),
        "thumbnail_path": NSNull()
    ]))
}

private func deletionDocument(currentTarget: String = deletionTarget, globallyEnabled: Bool = true) -> AutomationDocument {
    let preset = AutomationPreset(name: "Current", rules: [
        AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: currentTarget, activatedAt: deletionInstant)])
    return AutomationDocument(globalEnabled: globallyEnabled, activatedAt: deletionInstant,
        presets: [preset], activePresetID: preset.id)
}

@MainActor private final class DeletionTrace {
    var events: [String] = []
    func record(_ value: String) { events.append(value) }
}

@MainActor private final class DeletionManualGate: AutomationManualSelectionManaging {
    let trace: DeletionTrace
    private(set) var active = false
    private(set) var begins = 0
    private(set) var completions = 0
    private var request: AutomationManualRequest?
    init(trace: DeletionTrace) { self.trace = trace }
    func begin(purpose: AutomationManualPurpose, timeout: Duration) async throws -> AutomationManualRequest {
        #expect(!active)
        #expect(purpose == .libraryMutation)
        active = true; begins += 1; trace.record("manual.begin")
        let value = AutomationManualRequest(requestedAt: deletionInstant, ownerPID: getpid(), purpose: purpose)
        request = value
        return value
    }
    func complete(_ request: AutomationManualRequest, at completedAt: Date) throws {
        #expect(active && self.request == request)
        completions += 1; active = false; self.request = nil; trace.record("manual.complete")
    }
    func abandon() { active = false; request = nil; trace.record("manual.abandon") }
}

@MainActor private final class DeletionService: AutomationServiceManaging {
    var status: AutomationServiceStatus = .enabled
    let storage: AutomationStore
    let manual: DeletionManualGate
    let trace: DeletionTrace
    var stopFailure: BackendFailure?
    private(set) var stops = 0
    private(set) var registrations = 0
    init(storage: AutomationStore, manual: DeletionManualGate, trace: DeletionTrace) {
        self.storage = storage; self.manual = manual; self.trace = trace
    }
    func enable() async throws { registrations += 1; status = .enabled }
    func stopAndUnregister(timeout: Duration) async throws -> AutomationStopRequest? {
        // A real stop needs rules.lock. This check fails if the deletion service
        // tries to stop while its async rules transaction is still held.
        let current = try storage.loadRules()
        try storage.withRulesSnapshot(expected: current) { #expect(manual.active) }
        stops += 1; trace.record("service.stop")
        if let stopFailure { throw stopFailure }
        status = .notRegistered
        return nil
    }
}

private actor DeletionBackend: WallpaperBackend {
    let trace: DeletionTrace
    var items: [WallpaperItem]
    var preflightFailure: BackendFailure?
    var removeFailure: BackendFailure?
    var removeStatus = "removed"
    var denyReorder = false
    func failOrdering() { denyReorder = true }
    var failAfterRemoving = false
    var undoID: String?
    func offerUndo() { undoID = "txn-undo-fixture" }
    func loseRemovalResult() { failAfterRemoving = true }
    var removeAssetID = deletionTarget
    var refreshFails = false
    private var remainingListFailures = 0
    private var blockCompensationRead = false
    func delayCompensationRead() { blockCompensationRead = true }
    private var holdRemove = false
    private var removeContinuation: CheckedContinuation<Void, Never>?
    private(set) var listCount = 0
    private(set) var removeCount = 0
    private(set) var removeReturned = false

    init(items: [WallpaperItem], trace: DeletionTrace) { self.items = items; self.trace = trace }
    func rejectPreflight() { preflightFailure = BackendFailure(code: "unsafe_entry", message: "Shared resource") }
    func holdRemoval() { holdRemove = true }
    func releaseRemoval() { removeContinuation?.resume(); removeContinuation = nil }
    func failRemoval(_ code: String) { removeFailure = BackendFailure(code: code, message: "Synthetic removal failure") }
    func invalidResult(status: String = "removed", assetID: String = deletionTarget) {
        removeStatus = status; removeAssetID = assetID
    }
    func failRefreshAfterRemoval() { refreshFails = true }
    func failNextLists(_ count: Int) { remainingListFailures = count }
    func waitForRemoval() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while removeCount == 0 || (holdRemove && removeContinuation == nil) {
            guard ContinuousClock.now < deadline else {
                throw BackendFailure(code: "test_timeout", message: "Deletion did not reach its fixture gate")
            }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
    func performRequest(_ arguments: [String], expectedCommand: String,
             progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        if expectedCommand == "reorder" {
            let preview = arguments.contains("--dry-run")
            let ids = arguments.dropFirst().filter { !$0.hasPrefix("--") }
            guard Set(ids) == Set(items.map(\.id)) else { throw BackendFailure(code: "catalog_changed", message: "Unexpected order") }
            if !preview {
                if denyReorder { throw BackendFailure(code: "busy", message: "Order conflict") }
                items = ids.compactMap { id in items.first { $0.id == id } }
            }
            return try BackendEvent.decode(JSONSerialization.data(withJSONObject: [
                "version": 1, "type": "result", "command": "reorder", "status": preview ? "planned" : "reordered"
            ]))
        }
        if expectedCommand == "restore", arguments[1] == undoID {
            let preview = arguments.contains("--dry-run")
            if !preview { items.append(try deletionItem()) }
            return try BackendEvent.decode(JSONSerialization.data(withJSONObject: [
                "version": 1, "type": "result", "command": "restore", "status": preview ? "planned" : "restored",
                "restored_id": arguments[1], "backup_id": arguments[1]
            ]))
        }
        if expectedCommand == "list" {
            listCount += 1; await trace.record("list")
            if removeReturned && blockCompensationRead {
                blockCompensationRead = false
                throw BackendFailure(code: "busy", message: "Fixture reader temporarily unavailable")
            }
            if remainingListFailures > 0 {
                remainingListFailures -= 1
                throw BackendFailure(code: "read_failed", message: "Synthetic temporary library read failure")
            }
            if refreshFails && removeReturned {
                throw BackendFailure(code: "read_failed", message: "Synthetic refresh failure after committed deletion")
            }
            let data = try JSONEncoder().encode(items)
            let objects = try JSONSerialization.jsonObject(with: data)
            return try BackendEvent.decode(JSONSerialization.data(withJSONObject: [
                "version": 1, "type": "result", "command": "list", "backend_state": "ready",
                "items": objects, "capabilities": ["activation_v1": true]
            ]))
        }
        guard expectedCommand == "remove", arguments.count > 1, arguments[1] == deletionTarget else {
            throw BackendFailure(code: "test_unexpected_io", message: "Unexpected synthetic deletion command")
        }
        if arguments.contains("--dry-run") {
            await trace.record("remove.review")
            if let preflightFailure { throw preflightFailure }
            return try BackendEvent.decode(JSONSerialization.data(withJSONObject: [
                "version": 1, "type": "result", "command": "remove", "status": "planned", "asset_id": deletionTarget
            ]))
        }
        removeCount += 1; await trace.record("remove.begin")
        if holdRemove {
            await withCheckedContinuation { removeContinuation = $0 }
            holdRemove = false
        }
        removeReturned = true; await trace.record("remove.end")
        if let removeFailure { throw removeFailure }
        items.removeAll { $0.id == deletionTarget }
        if failAfterRemoving { throw BackendFailure(code: "io_error", message: "Lost terminal response") }
        return try BackendEvent.decode(JSONSerialization.data(withJSONObject: [
            "version": 1, "type": "result", "command": "remove", "status": removeStatus,
            "asset_id": removeAssetID, "backup_id": undoID ?? "synthetic-deletion-backup"
        ]))
    }
}

@MainActor private final class DeletionFixture {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("phonto-wallpaper-deletion-\(UUID())")
    let storage: AutomationStore
    let trace = DeletionTrace()
    let manual: DeletionManualGate
    let service: DeletionService
    let backend: DeletionBackend
    init(document: AutomationDocument? = deletionDocument(), items: [WallpaperItem]? = nil) throws {
        storage = AutomationStore(directory: root)
        manual = DeletionManualGate(trace: trace)
        service = DeletionService(storage: storage, manual: manual, trace: trace)
        backend = try DeletionBackend(items: items ?? [deletionItem(), deletionItem(deletionReplacement), deletionItem(deletionOther)], trace: trace)
        if let document { _ = try storage.saveRules(document, expectedRevision: nil, now: deletionInstant) }
    }
    func coordinator() -> WallpaperDeletionCoordinator {
        WallpaperDeletionCoordinator(storage: storage, service: service, manualSelection: manual, now: { deletionInstant })
    }
    func plan() throws -> WallpaperDeletionPlan {
        WallpaperDeletionPlan(targetID: deletionTarget, original: try storage.loadRules())
    }
    func automation() -> AutomationViewModel {
        let model = AutomationViewModel(directory: root, service: service, manualSelection: manual)
        model.refresh()
        return model
    }
    func dispose() { try? FileManager.default.removeItem(at: root) }
}

@Test @MainActor func wallpaperDeletionResolvesEveryPresetWithMixedReplacementAndRemoval() throws {
    let first = AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: deletionTarget)
    let untouched = AutomationRule(trigger: .daily(hour: 20, minute: 0), targetID: deletionOther)
    let alternate = AutomationRule(trigger: .appearance(.dark), targetID: deletionTarget.lowercased())
    let removed = AutomationRule(trigger: .solarAltitude(degrees: -6, direction: .falling), targetID: deletionTarget)
    let current = AutomationPreset(name: "Current", rules: [first, untouched])
    let inactive = AutomationPreset(name: "Other", rules: [alternate, removed])
    let original = AutomationDocument(globalEnabled: true, presets: [current, inactive], activePresetID: current.id)
    var plan = WallpaperDeletionPlan(targetID: deletionTarget, original: original)
    #expect(plan.choices.map(\.id) == [first.id, alternate.id, removed.id])
    for index in plan.choices.indices where plan.choices[index].id != removed.id {
        plan.choices[index].action = .replaceWallpaper
        plan.choices[index].replacementID = plan.choices[index].id == first.id ? deletionReplacement : deletionOther
    }
    let updated = try #require(try plan.resolved(items: [deletionItem(deletionReplacement), deletionItem(deletionOther)], now: deletionInstant))
    #expect(updated.presets[0].rules.map(\.id) == [first.id, untouched.id])
    #expect(updated.presets[0].rules[0].targetID == deletionReplacement)
    #expect(updated.presets[0].rules[0].trigger == first.trigger && updated.presets[0].rules[1] == untouched)
    #expect(updated.presets[1].rules.count == 1 && updated.presets[1].rules[0].id == alternate.id)
    #expect(updated.presets[1].rules[0].trigger == alternate.trigger)
    #expect(updated.globalEnabled && updated.alignmentRequest?.presetID == current.id)
}

@Test @MainActor func wallpaperDeletionKeepsEmptyPresetsAndDisablesOnlyWhenCurrentBecomesEmpty() throws {
    for currentIsAffected in [false, true] {
        let current = AutomationPreset(name: "Current", rules: [AutomationRule(trigger: .appearance(.light),
            targetID: currentIsAffected ? deletionTarget : deletionOther)])
        let other = AutomationPreset(name: "Other", rules: [AutomationRule(trigger: .appearance(.dark), targetID: deletionTarget)])
        let original = AutomationDocument(globalEnabled: true, presets: [current, other], activePresetID: current.id)
        let plan = WallpaperDeletionPlan(targetID: deletionTarget, original: original)
        let updated = try #require(try plan.resolved(items: [], now: deletionInstant))
        #expect(updated.presets.map(\.id) == original.presets.map(\.id) && updated.activePresetID == current.id)
        #expect(updated.presets[1].rules.isEmpty && updated.rules.isEmpty == currentIsAffected)
        #expect(updated.globalEnabled == !currentIsAffected && plan.disablesAutomation == currentIsAffected)
        #expect(Set(plan.emptyPresetNames) == Set(currentIsAffected ? ["Current", "Other"] : ["Other"]))
        #expect(updated.alignmentRequest == nil)
    }
}

@Test @MainActor func wallpaperDeletionConfirmationRejectsInvalidAndSelfReplacement() throws {
    let fixture = try DeletionFixture(); defer { fixture.dispose() }
    let automation = fixture.automation(), item = try deletionItem()
    let model = WallpaperDeletionModel(item: item, automation: automation)
    model.load()
    #expect(model.canConfirm(items: [item]))
    model.choices[0].action = .replaceWallpaper
    #expect(!model.canConfirm(items: [item, try deletionItem(deletionReplacement)]))
    model.choices[0].replacementID = deletionTarget.lowercased()
    #expect(!model.canConfirm(items: [item]))
    model.choices[0].replacementID = deletionReplacement
    #expect(!model.canConfirm(items: [item, try deletionItem(deletionReplacement, resource: "unsafe")]))
    #expect(!model.canConfirm(items: [item, try deletionItem(deletionReplacement, ownershipChanged: true)]))
    #expect(!model.canConfirm(items: [item, try deletionItem(deletionReplacement, video: false)]))
    #expect(model.canConfirm(items: [item, try deletionItem(deletionReplacement, selected: true)]))
    model.choices = []
    #expect(!model.canConfirm(items: [item, try deletionItem(deletionReplacement)]))
}

@Test @MainActor func uninstalledManagerCannotChangeLinkedRulesByDeletingOrReplacing() async throws {
    let fixture = try DeletionFixture()
    defer { fixture.dispose() }
    let original = try fixture.storage.loadRules()
    let copy = AutomationViewModel(directory: fixture.root, manualSelection: fixture.manual)
    let target = try deletionItem(), other = try deletionItem(deletionReplacement)
    let library = catalogReadyFixture(AppStore(client: fixture.backend))
    library.items = [target, other]
    let replacement = VersionReplacement(original: target, replacement: other, reviewedOrder: [target.id, other.id])
    for change in [nil, replacement] {
        let model = WallpaperDeletionModel(item: target, automation: copy, replacement: change)
        model.load()
        #expect(!model.loaded && model.failure?.detailKey == "automation.install_required")
        #expect(!model.canConfirm(items: library.items))
        #expect(model.confirm(library: library, automation: copy) == nil)
    }
    #expect(try fixture.storage.loadRules() == original)
    #expect(fixture.manual.begins == 0)
    #expect(await fixture.backend.removeCount == 0)
    let unlinked = WallpaperDeletionModel(item: other, automation: copy)
    unlinked.load()
    #expect(unlinked.canConfirm(items: library.items))
}

@Test @MainActor func wallpaperDeletionRejectsStaleUnreferencedPlansBeforeAnyBackendCall() async throws {
    for originallyAbsent in [false, true] {
        let fixture = try DeletionFixture(document: originallyAbsent ? nil : deletionDocument(currentTarget: deletionOther))
        defer { fixture.dispose() }
        let plan = try fixture.plan()
        #expect(plan.choices.isEmpty)
        var changed = try fixture.storage.loadRules() ?? deletionDocument()
        if !originallyAbsent { changed.rules.append(AutomationRule(trigger: .appearance(.dark), targetID: deletionTarget)) }
        let saved = try fixture.storage.saveRules(changed, expectedRevision: originallyAbsent ? nil : changed.revision,
            now: deletionInstant.addingTimeInterval(60))
        let outcome = await fixture.coordinator().remove(plan, backend: fixture.backend)
        #expect(outcome.removed == nil && !outcome.rulesWereSaved && outcome.failure != nil)
        #expect(await fixture.backend.listCount == 0)
        #expect(await fixture.backend.removeCount == 0)
        #expect(try fixture.storage.loadRules() == saved)
        #expect(fixture.manual.begins == 1 && fixture.manual.completions == 1 && !fixture.manual.active)
    }
}

@Test @MainActor func wallpaperDeletionFreshPreflightRejectsUnavailableTargetOrReplacementBeforeSaving() async throws {
    for scenario in ["selected", "unsafe-target", "missing-target", "missing-replacement", "unsafe-replacement", "changed-replacement", "missing-video"] {
        let target = try deletionItem(selected: scenario == "selected", resource: scenario == "unsafe-target" ? "unsafe" : "ready")
        let replacement = try deletionItem(deletionReplacement,
            resource: scenario == "unsafe-replacement" ? "unsafe" : "ready",
            ownershipChanged: scenario == "changed-replacement", video: scenario != "missing-video")
        var items = [target, replacement]
        if scenario == "missing-target" { items.removeAll { $0.id == deletionTarget } }
        if scenario == "missing-replacement" { items.removeAll { $0.id == deletionReplacement } }
        let fixture = try DeletionFixture(items: items); defer { fixture.dispose() }
        var plan = try fixture.plan()
        plan.choices[0].action = .replaceWallpaper; plan.choices[0].replacementID = deletionReplacement
        let before = try Data(contentsOf: fixture.root.appendingPathComponent("rules.json"))
        let outcome = await fixture.coordinator().remove(plan, backend: fixture.backend)
        #expect(outcome.removed == nil && !outcome.rulesWereSaved && outcome.failure != nil)
        #expect(await fixture.backend.listCount == 1)
        #expect(await fixture.backend.removeCount == 0)
        #expect(try Data(contentsOf: fixture.root.appendingPathComponent("rules.json")) == before)
        #expect(fixture.manual.completions == 1 && !fixture.manual.active && fixture.service.stops == 0)
    }
}

@Test @MainActor func wallpaperDeletionCompensatesOnlyConfirmedFailuresAndCompletesAfterDrain() async throws {
    for code in ["busy", "in_use", "protocol_error"] {
        let fixture = try DeletionFixture(); defer { fixture.dispose() }
        var plan = try fixture.plan()
        plan.choices[0].action = .replaceWallpaper; plan.choices[0].replacementID = deletionReplacement
        await fixture.backend.failRemoval(code)
        await fixture.backend.holdRemoval()
        let coordinator = fixture.coordinator()
        let operation = Task { await coordinator.remove(plan, backend: fixture.backend) }
        try await fixture.backend.waitForRemoval()
        #expect(fixture.manual.active && fixture.manual.completions == 0)
        #expect(try fixture.storage.loadRules()?.rules.first?.targetID == deletionReplacement)
        await fixture.backend.releaseRemoval()
        let outcome = await operation.value
        let uncertain = code == "protocol_error"
        #expect(outcome.removed == nil && outcome.rulesWereSaved == uncertain && outcome.failure?.code == code)
        let expectedTarget = uncertain ? deletionReplacement : deletionTarget
        #expect(try fixture.storage.loadRules()?.rules.first?.targetID == expectedTarget)
        let sequence = ["manual.begin", "list", "remove.review", "remove.begin", "remove.end"]
        #expect(fixture.trace.events == sequence + (uncertain ? [] : ["list"]) + ["manual.complete"])
        #expect(fixture.manual.completions == 1 && !fixture.manual.active && fixture.service.stops == 0)
    }
}

@Test @MainActor func wallpaperDeletionInactiveEmptyPresetDoesNotStopCurrentAutomation() async throws {
    let current = AutomationPreset(name: "Current", rules: [
        AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: deletionOther)])
    let inactive = AutomationPreset(name: "Other", rules: [
        AutomationRule(trigger: .appearance(.dark), targetID: deletionTarget)])
    let document = AutomationDocument(globalEnabled: true, presets: [current, inactive], activePresetID: current.id)
    let fixture = try DeletionFixture(document: document); defer { fixture.dispose() }
    let before = try #require(try fixture.storage.loadRules())
    let outcome = await fixture.coordinator().remove(try fixture.plan(), backend: fixture.backend)
    let saved = try #require(try fixture.storage.loadRules())
    #expect(outcome.removed?.assetID == deletionTarget && outcome.rulesWereSaved && outcome.failure == nil)
    #expect(saved.globalEnabled && saved.activePresetID == current.id && saved.presets[1].rules.isEmpty)
    #expect(saved.presets[0].rules == before.presets[0].rules && saved.alignmentRequest == nil)
    #expect(fixture.service.stops == 0 && fixture.service.registrations == 0 && fixture.manual.completions == 1)
}

@Test @MainActor func wallpaperDeletionCancellationKeepsLeasesUntilRemoveDrainsThenStopsEmptyCurrent() async throws {
    let fixture = try DeletionFixture(); defer { fixture.dispose() }
    let plan = try fixture.plan(), coordinator = fixture.coordinator()
    await fixture.backend.holdRemoval()
    let operation = Task { await coordinator.remove(plan, backend: fixture.backend) }
    try await fixture.backend.waitForRemoval()
    operation.cancel()
    let saved = try #require(try fixture.storage.loadRules())
    #expect(saved.presets.count == 1 && saved.activePresetID == plan.original?.activePresetID && saved.rules.isEmpty)
    #expect(!saved.globalEnabled && fixture.manual.active && fixture.manual.completions == 0 && fixture.service.stops == 0)
    #expect(throws: AutomationStoreError.lockUnavailable) { try fixture.storage.saveRules(saved, expectedRevision: saved.revision) }
    await fixture.backend.releaseRemoval()
    let outcome = await operation.value
    #expect(outcome.removed?.assetID == deletionTarget && outcome.failure == nil && outcome.rulesWereSaved)
    #expect(fixture.service.stops == 1 && fixture.manual.completions == 1 && !fixture.manual.active)
    #expect(fixture.trace.events == ["manual.begin", "list", "remove.review", "remove.begin", "remove.end", "service.stop", "manual.complete"])
    _ = try fixture.storage.saveRules(saved, expectedRevision: saved.revision)
}

@Test @MainActor func wallpaperDeletionRejectsWrongAssetOrIncompleteRemovalResult() async throws {
    for wrongAsset in [false, true] {
        let fixture = try DeletionFixture(); defer { fixture.dispose() }
        var plan = try fixture.plan()
        plan.choices[0].action = .replaceWallpaper; plan.choices[0].replacementID = deletionReplacement
        await fixture.backend.invalidResult(status: wrongAsset ? "removed" : "planned",
            assetID: wrongAsset ? deletionOther : deletionTarget)
        let outcome = await fixture.coordinator().remove(plan, backend: fixture.backend)
        #expect(outcome.removed == nil && outcome.rulesWereSaved && outcome.failure?.code == "protocol_error")
        #expect(try fixture.storage.loadRules()?.rules.first?.targetID == deletionReplacement)
        #expect(fixture.manual.completions == 1 && !fixture.manual.active)
    }
}

@Test @MainActor func wallpaperDeletionModelWaitsForQuitAndDoesNotRelabelRefreshFailure() async throws {
    let fixture = try DeletionFixture(document: nil); defer { fixture.dispose() }
    let automation = fixture.automation(), item = try deletionItem()
    var quitCompletions = 0
    let library = AppStore(client: fixture.backend, completeDeferredQuit: { quitCompletions += 1 },
        locationProbeStatus: { .notRegistered }, locationProbeHasRetainedState: { false },
        automationStatus: { .notRegistered }, stopAutomation: {})
    automation.connectQuitLifecycle(to: library)
    library.items = [item]; library.deleteCandidate = item; library.previewItem = item
    let model = WallpaperDeletionModel(item: item, automation: automation)
    model.load()
    await fixture.backend.holdRemoval(); await fixture.backend.failRefreshAfterRemoval()
    let operation = try #require(model.confirm(library: library, automation: automation))
    try await fixture.backend.waitForRemoval()
    #expect(library.operationActive && automation.busy && model.busy && library.previewItem == nil)
    library.requestQuitAfterCurrent()
    #expect(quitCompletions == 0)
    await fixture.backend.releaseRemoval(); await operation.value
    #expect(quitCompletions == 1 && !library.operationActive && !automation.busy && !model.busy)
    #expect(library.deleteCandidate == nil && library.notice == L10n.text("ui.notice.deleted"))
    #expect(model.failure == nil && library.libraryRefreshFailure?.code == "library_refresh_failed")
    #expect(await fixture.backend.removeCount == 1)
}

@Test @MainActor func wallpaperDeletionReviewAgainRefreshesLibraryAndReferencesForSameSheetRetry() async throws {
    let fixture = try DeletionFixture(); defer { fixture.dispose() }
    let automation = fixture.automation(), item = try deletionItem()
    let library = AppStore(client: fixture.backend, locationProbeStatus: { .notRegistered },
        locationProbeHasRetainedState: { false }, automationStatus: { .notRegistered }, stopAutomation: {})
    library.items = [item]; library.deleteCandidate = item
    let model = WallpaperDeletionModel(item: item, automation: automation)
    model.load()
    let before = try Data(contentsOf: fixture.root.appendingPathComponent("rules.json"))
    await fixture.backend.failNextLists(3)
    await (try #require(model.confirm(library: library, automation: automation))).value
    #expect(!model.loaded && model.failure != nil && library.libraryRefreshFailure != nil && !library.mayMutate)
    #expect(library.deleteCandidate?.id == item.id && !model.rulesWereSaved)
    #expect(try Data(contentsOf: fixture.root.appendingPathComponent("rules.json")) == before)
    #expect(await fixture.backend.removeCount == 0)

    await (try #require(model.reviewAgain(library: library, automation: automation))).value
    #expect(!model.loaded && model.failure?.code == "library_refresh_failed")
    #expect(library.failure != nil && library.libraryRefreshFailure != nil)

    var changed = try #require(try fixture.storage.loadRules())
    changed.presets.append(AutomationPreset(name: "Added while unavailable", rules: [
        AutomationRule(trigger: .appearance(.dark), targetID: deletionTarget)]))
    _ = try fixture.storage.saveRules(changed, expectedRevision: changed.revision, now: deletionInstant.addingTimeInterval(60))
    await (try #require(model.reviewAgain(library: library, automation: automation))).value
    #expect(model.loaded && model.failure == nil && library.libraryRefreshFailure == nil && library.failure == nil)
    #expect(model.choices.count == 2 && model.canConfirm(items: library.items) && library.mayMutate)
    #expect(library.deleteCandidate?.id == item.id)
    #expect(await fixture.backend.removeCount == 0)

    await (try #require(model.confirm(library: library, automation: automation))).value
    #expect(library.deleteCandidate == nil && library.notice == L10n.text("ui.notice.deleted"))
    #expect(model.failure == nil && model.rulesWereSaved)
    #expect(await fixture.backend.removeCount == 1)
    #expect(fixture.manual.begins == 2 && fixture.manual.completions == 2)
}

@MainActor private final class DeletionLayoutFrame { var root = CGRect.zero }
@MainActor private func deletionScrollViews(_ root: NSView) -> [NSScrollView] {
    (root as? NSScrollView).map { [$0] } ?? root.subviews.flatMap(deletionScrollViews)
}

@Test(arguments: [0, 4]) @MainActor
func wallpaperDeletionNativeConfirmationFitsReferenceCountsAndLongNames(referenceCount: Int) async throws {
    LayoutTestSupport.prepareApplication()
    var document = deletionDocument(currentTarget: deletionOther)
    if referenceCount > 0 {
        document.presets = (0..<2).map { index in
            AutomationPreset(name: "\(index + 1) " + String(repeating: "A long preset name ", count: 3), rules: (0..<2).map { rule in
                AutomationRule(trigger: .daily(hour: 7 + rule, minute: 15), targetID: deletionTarget)
            })
        }
        document.activePresetID = document.presets[0].id
    }
    let fixture = try DeletionFixture(document: document); defer { fixture.dispose() }
    let item = try deletionItem(name: referenceCount == 0 ? "Synthetic wallpaper" : String(repeating: "A long wallpaper title ", count: 6))
    let replacement = try deletionItem(deletionReplacement, name: String(repeating: "Replacement title ", count: 4))
    let before = try Data(contentsOf: fixture.root.appendingPathComponent("rules.json"))
    for size in [CGSize(width: 560, height: 640), CGSize(width: 760, height: 720)] {
        let automation = fixture.automation(), library = AppStore(client: fixture.backend)
        library.items = [item, replacement]; library.deleteCandidate = item
        let frame = DeletionLayoutFrame()
        let (host, window) = LayoutTestSupport.mount(WallpaperDeletionView(item: item, store: library, automation: automation)
            .environment(\.locale, AppLanguage.current.locale)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame.root = $0 }, size: size)
        defer { LayoutTestSupport.unmount(window) }
        for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        #expect(frame.root.width > 0 && frame.root.height > 0)
        #expect(frame.root.width <= size.width + 1 && frame.root.height <= size.height + 1)
        #expect(frame.root.minX >= -1 && frame.root.minY >= -1)
        let scrolls = deletionScrollViews(host)
        #expect(referenceCount == 0 ? scrolls.isEmpty : !scrolls.isEmpty)
        for scroll in scrolls {
            let rect = host.convert(scroll.bounds, from: scroll)
            #expect(rect.minX >= -1 && rect.maxX <= size.width + 1)
            #expect(rect.minY >= -1 && rect.maxY <= size.height + 1)
        }
        #expect(library.deleteCandidate?.id == item.id && !library.operationActive && !automation.busy)
        try LayoutTestSupport.snapshot(host, name: "wallpaper-deletion-\(referenceCount)-\(Int(size.width))")
    }
    #expect(fixture.manual.begins == 0 && fixture.service.stops == 0 && fixture.service.registrations == 0)
    #expect(await fixture.backend.listCount == 0)
    #expect(await fixture.backend.removeCount == 0)
    #expect(try Data(contentsOf: fixture.root.appendingPathComponent("rules.json")) == before)
}

@Test @MainActor func rejectedDeletionPreviewLeavesLinkedPresetsByteIdentical() async throws {
    let fixture = try DeletionFixture()
    defer { fixture.dispose() }
    var plan = try fixture.plan()
    plan.choices[0].action = .replaceWallpaper
    plan.choices[0].replacementID = deletionReplacement
    let rules = fixture.root.appendingPathComponent("rules.json")
    let before = try Data(contentsOf: rules)
    await fixture.backend.rejectPreflight()
    let outcome = await fixture.coordinator().remove(plan, backend: fixture.backend)
    #expect(outcome.failure?.code == "unsafe_entry" && !outcome.rulesWereSaved && outcome.removed == nil)
    #expect(try Data(contentsOf: rules) == before)
    #expect(await fixture.backend.removeCount == 0)
    #expect(fixture.trace.events == ["manual.begin", "list", "remove.review", "manual.complete"])
    #expect(!fixture.manual.active && fixture.service.stops == 0)
}

@Test func sharedOrEmptyTargetsCannotBeOfferedToAnAutomationRule() throws {
    for (state, video, thumbnail) in [("unsafe", 100, 20), ("unprotected", 0, 20), ("protected", 100, 0)] {
        let item = try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: [
            "id": deletionTarget, "name": "Unusable target", "resource_state": "ready", "selection": "not_selected",
            "video_path": "/fixture/movie.mov", "can_delete": false, "protection_state": state,
            "storage": ["video_bytes": video, "thumbnail_bytes": thumbnail, "reclaimable_bytes": 0]
        ]))
        #expect(!item.isAvailableAsAutomationTarget)
        #expect(!item.isReadyForActivation)
    }
}

@Test @MainActor func deletionFailureRestoresLastRuleOnlyWhenTargetIsStillUsable() async throws {
    for lost in [false, true] {
        let fixture = try DeletionFixture()
        defer { fixture.dispose() }
        let original = try #require(try fixture.storage.loadRules())
        if !lost { await fixture.backend.delayCompensationRead() }
        if lost { await fixture.backend.loseRemovalResult() }
        else { await fixture.backend.failRemoval("busy") }
        let result = await fixture.coordinator().remove(try fixture.plan(), backend: fixture.backend)
        let config = try #require(try fixture.storage.loadRules())
        #expect(config.globalEnabled == !lost)
        if !lost {
            #expect(config.presets == original.presets && config.activatedAt == original.activatedAt)
            #expect(config.revision == original.revision + 2)
            #expect(await fixture.backend.listCount == 3)
        }
        #expect(config.rules.isEmpty == lost)
        #expect(result.rulesWereSaved == lost && result.failure != nil)
        #expect(fixture.service.stops == (lost ? 1 : 0))
    }
}

@Test @MainActor func deletionUndoProtectsLaterPresetChangesAndLeavesStoppedAutomationDisabled() async throws {
    for edited in [false, true] {
        let fixture = try DeletionFixture()
        defer { fixture.dispose() }
        await fixture.backend.offerUndo()
        let result = await fixture.coordinator().remove(try fixture.plan(), backend: fixture.backend)
        let undo = try #require(result.undo)
        let store = AppStore(client: fixture.backend)
        store.backupID = undo.backupID; store.deletionUndo = undo
        if edited {
            var current = try #require(try fixture.storage.loadRules())
            current.presets[0].name = "Edited later"
            try fixture.storage.saveRules(current, expectedRevision: current.revision)
        }
        let automation = fixture.automation()
        let action = try #require(store.undoDeletion(undo.backupID, automation: automation))
        await action.value
        let rules = try #require(try fixture.storage.loadRules())
        #expect(rules.rules.isEmpty == edited)
        #expect(!rules.globalEnabled)
        if edited { #expect(rules.presets[0].name == "Edited later") }
        #expect(store.items.contains { $0.id == deletionTarget })
        #expect(store.undoDeletionID == nil && !fixture.manual.active && !store.operationActive)
    }
}

@Test @MainActor func verifiedReplacementMovesOnlyNewVersionAndTransfersAllReferences() async throws {
    for fail in [true, false] {
        let old = try deletionItem(), new = try deletionItem(deletionReplacement)
        let items = [old, try deletionItem(deletionOther), new]
        var document = deletionDocument()
        document.presets.append(AutomationPreset(name: "Also linked", rules: [
            AutomationRule(trigger: .appearance(.dark), targetID: deletionTarget)]))
        let fixture = try DeletionFixture(document: document, items: items)
        defer { fixture.dispose() }
        if fail { await fixture.backend.failOrdering() }
        let change = VersionReplacement(original: old, replacement: new, reviewedOrder: items.map(\.id))
        let plan = WallpaperDeletionPlan(targetID: old.id, original: try fixture.storage.loadRules(), replacement: change)
        #expect(plan.choices.count == 2)
        #expect(plan.choices.allSatisfy { $0.replacementID == new.id && $0.action == .replaceWallpaper })
        #expect(throws: BackendFailure.self) { try change.validate([new, old, items[1]]) }
        let outcome = await fixture.coordinator().remove(plan, backend: fixture.backend)
        let expected = fail ? old.id : new.id
        let writes = await fixture.backend.removeCount
        #expect(writes == (fail ? 0 : 1))
        let after = await fixture.backend.items
        #expect(after.map(\.id) == (fail ? items.map(\.id) : [new.id, deletionOther]))
        let saved = try #require(try fixture.storage.loadRules())
        #expect(saved.presets.flatMap(\.rules).allSatisfy { $0.targetID == expected })
        #expect(saved.globalEnabled && !fixture.manual.active)
        #expect((outcome.removed == nil) == fail)
    }
}
