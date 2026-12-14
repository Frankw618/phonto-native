import AppKit
import Foundation
@testable import PhontoCore
import Testing
@testable import PhontoManager

private extension AutomationControl {
    func prepareForEnable() throws {
        try AutomationStore(rootURL: rootURL).withRulesLease {
            try prepareForEnableUnderRulesLease(expecting: stopRequest())
        }
    }
}

private func handoffExecutableIdentity(_ inode: UInt64, hash: String) -> AutomationExecutableIdentity {
    // Decode the public value type without widening its production interface
    // solely to construct a synthetic cross-module fixture.
    try! JSONDecoder().decode(AutomationExecutableIdentity.self, from: JSONSerialization.data(
        withJSONObject: ["device": UInt64(1), "inode": inode, "sha256": String(repeating: hash, count: 64)]))
}

@MainActor private final class LocationHandoffEvents {
    var values: [String] = []
}

@MainActor private final class LocationHandoffLatch {
    var entered = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        entered = true
        if !released { await withCheckedContinuation { continuation = $0 } }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

@MainActor private final class LocationHandoffService: AutomationServiceManaging {
    var status: AutomationServiceStatus
    var stopFailure: BackendFailure?
    var enableFailure: BackendFailure?
    var beforeEnable: (() throws -> Void)?
    var beforeStopReturns: (() async throws -> Void)?
    var readStop: () throws -> AutomationStopRequest? = { nil }
    var issueStop: () throws -> AutomationStopRequest? = { nil }
    var clearStop: () throws -> Void = {}
    let events: LocationHandoffEvents
    init(enabled: Bool, events: LocationHandoffEvents) {
        status = enabled ? .enabled : .notRegistered; self.events = events
    }
    func enable() async throws { try await enable(validating: {}) }
    func enable(validating validate: @escaping @MainActor () throws -> Void) async throws {
        let expectedStop = try readStop()
        try validate()
        events.values.append("enable")
        do {
            try beforeEnable?()
            let currentStop = try readStop()
            guard currentStop == expectedStop || currentStop == nil else {
                throw BackendFailure(code: "automation_blocked", message: "A newer stop request interrupted synthetic startup")
            }
            try validate()
            if let enableFailure { throw enableFailure }
            try clearStop()
            status = .enabled
            try validate()
        } catch { status = .notRegistered; throw error }
    }
    @discardableResult func stopAndUnregister(timeout: Duration) async throws -> AutomationStopRequest? {
        events.values.append("stop")
        if let stopFailure { throw stopFailure }
        status = .notRegistered
        let issuedStop = try issueStop()
        try await beforeStopReturns?()
        return issuedStop
    }
}

@MainActor private final class LocationHandoffGate: AutomationManualSelectionManaging {
    let gate: AutomationManualSelectionGate
    let events: LocationHandoffEvents
    var beforeDrain: (() async -> Void)?
    var completionTime: Date?
    var receivedCancellationWhileDraining = false
    init(directory: URL, events: LocationHandoffEvents) {
        gate = AutomationManualSelectionGate(rootURL: directory, confirmNoWriters: {})
        self.events = events
    }
    func begin(purpose: AutomationManualPurpose, timeout: Duration) async throws -> AutomationManualRequest {
        events.values.append("drain")
        await beforeDrain?()
        receivedCancellationWhileDraining = Task.isCancelled
        return try await gate.begin(purpose: purpose, timeout: timeout)
    }
    func complete(_ request: AutomationManualRequest, at date: Date) throws {
        events.values.append("complete")
        try gate.complete(request, at: date)
        completionTime = date
    }
    func abandon() { events.values.append("abandon"); gate.abandon() }
}

@MainActor private final class LocationHandoffFixture {
    let directory: URL
    let storage: AutomationStore
    let events = LocationHandoffEvents()
    let service: LocationHandoffService
    let gate: LocationHandoffGate
    var identity = AutomationAppIdentity(appPath: "/synthetic/Phonto.app", version: "0.12.2", build: "39",
        sourceSHA256: String(repeating: "a", count: 64), device: 1, inode: 2,
        backend: handoffExecutableIdentity(3, hash: "b"),
        agent: handoffExecutableIdentity(4, hash: "c"))
    let initialRules: Data
    let initialRuntime: Data
    let revision: UInt64
    var completionDate = Date(timeIntervalSince1970: 1_800_000_000)

    init(enabled: Bool) throws {
        directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("phonto-location-handoff-\(UUID().uuidString)")
        storage = AutomationStore(directory: directory)
        service = LocationHandoffService(enabled: enabled, events: events)
        gate = LocationHandoffGate(directory: directory, events: events)
        let document = try storage.saveRules(AutomationDocument(globalEnabled: enabled,
            presets: [], activePresetID: nil), expectedRevision: nil)
        revision = document.revision
        _ = try storage.saveRuntime(AutomationRuntime(), expectedRevision: nil)
        initialRules = try Data(contentsOf: directory.appendingPathComponent("rules.json"))
        initialRuntime = try Data(contentsOf: directory.appendingPathComponent("runtime.json"))
        service.readStop = { [gate] in try gate.gate.control.stopRequest() }
        service.issueStop = { [gate] in try gate.gate.control.requestStop() }
        service.clearStop = { [gate] in try gate.gate.control.prepareForEnable() }
    }
    func coordinator(authorize: (() async throws -> AutomationHelperLocationEvidence)? = nil,
                     cleanup: (() async throws -> Void)? = nil,
                     idle: @escaping () throws -> Void = {}) -> AutomationLocationAuthorizationCoordinator {
        AutomationLocationAuthorizationCoordinator(readRules: { try self.storage.loadRules() },
            inspectIdentity: { self.identity }, readStop: { try self.gate.gate.control.stopRequest() },
            service: service, manualSelection: gate,
            authorizeHelper: {
                self.events.values.append("permission")
                return try await authorize?() ?? AutomationHelperLocationEvidence(authorization: .authorized, usableFix: true)
            }, cleanAuthorization: {
                self.events.values.append("cleanup")
                try await cleanup?()
            }, confirmAuthorizationIdle: idle, now: { self.completionDate })
    }
    func expectOwnerFilesUnchanged() throws {
        #expect(try Data(contentsOf: directory.appendingPathComponent("rules.json")) == initialRules)
        #expect(try Data(contentsOf: directory.appendingPathComponent("runtime.json")) == initialRuntime)
    }
    func dispose() { try? FileManager.default.removeItem(at: directory) }
}

@MainActor private func waitForHandoff(_ condition: () -> Bool) async throws {
    let clock = ContinuousClock(), deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition() {
        guard clock.now < deadline else { Issue.record("The injected handoff did not reach its expected boundary"); return }
        try await Task.sleep(for: .milliseconds(1))
    }
}

@Test(arguments: [false, true]) @MainActor
func helperLocationHandoffPreservesOwnerFilesAndRestoresOnlyRequestedService(enabled: Bool) async throws {
    let fixture = try LocationHandoffFixture(enabled: enabled); defer { fixture.dispose() }
    let outcome = await fixture.coordinator().authorize(expectedRevision: fixture.revision)
    #expect(outcome.succeeded)
    #expect(fixture.events.values == (enabled
        ? ["drain", "stop", "permission", "cleanup", "enable", "complete"]
        : ["drain", "permission", "cleanup", "complete"]))
    #expect(fixture.service.status == (enabled ? .enabled : .notRegistered))
    let request = try #require(try fixture.gate.gate.control.manualRequest())
    #expect(try fixture.gate.gate.control.manualCompletion(for: request)?.completedAt == fixture.completionDate)
    try fixture.expectOwnerFilesUnchanged()
}

@Test @MainActor func helperLocationDenialRestoresExistingServiceWithoutSavingOptIn() async throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    let outcome = await fixture.coordinator(authorize: {
        AutomationHelperLocationEvidence(authorization: .denied, usableFix: false)
    }).authorize(expectedRevision: fixture.revision)
    #expect(!outcome.succeeded && outcome.evidence?.authorization == .denied)
    #expect(outcome.failure == nil && fixture.service.status == .enabled)
    try fixture.expectOwnerFilesUnchanged()
}

@Test @MainActor func helperLocationStartupRecoveryRemainsPausedUntilItsFinalCompletionTime() async throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    let initialTime = fixture.completionDate
    fixture.service.beforeEnable = {
        let request = try #require(try fixture.gate.gate.control.manualRequest())
        #expect(try fixture.gate.gate.control.manualCompletion(for: request) == nil)
        #expect(try fixture.gate.gate.control.manualOwnerIsActive(for: request))
        fixture.completionDate = initialTime.addingTimeInterval(30)
    }
    let outcome = await fixture.coordinator().authorize(expectedRevision: fixture.revision)
    #expect(outcome.succeeded)
    let request = try #require(try fixture.gate.gate.control.manualRequest())
    #expect(try fixture.gate.gate.control.manualCompletion(for: request)?.completedAt == initialTime.addingTimeInterval(30))
    try fixture.expectOwnerFilesUnchanged()
}

@Test @MainActor func helperLocationCancellationWaitsForHelperExitBeforeCleanupAndRestore() async throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    let helper = LocationHandoffLatch()
    let coordinator = fixture.coordinator(authorize: {
        await helper.wait()
        try Task.checkCancellation()
        return AutomationHelperLocationEvidence(authorization: .authorized, usableFix: true)
    })
    let operation = Task { await coordinator.authorize(expectedRevision: fixture.revision) }
    try await waitForHandoff { helper.entered }
    coordinator.cancel()
    #expect(fixture.events.values == ["drain", "stop", "permission"])
    #expect(fixture.service.status == .notRegistered)
    helper.release()
    let outcome = await operation.value
    #expect(outcome.cancelled && !outcome.succeeded && outcome.failure == nil)
    #expect(fixture.events.values.suffix(3) == ["cleanup", "enable", "complete"])
    try fixture.expectOwnerFilesUnchanged()
}

@Test @MainActor func cancellingCallerDuringDrainDoesNotCancelDrainOrRegisterANewOptIn() async throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    let drain = LocationHandoffLatch()
    fixture.gate.beforeDrain = { await drain.wait() }
    let coordinator = fixture.coordinator()
    let operation = Task { await coordinator.authorize(expectedRevision: fixture.revision) }
    try await waitForHandoff { drain.entered }
    operation.cancel()
    try await waitForHandoff { coordinator.cancellationRequested }
    #expect(fixture.events.values == ["drain"])
    drain.release()
    let outcome = await operation.value
    #expect(!fixture.gate.receivedCancellationWhileDraining)
    #expect(outcome.cancelled && !outcome.succeeded)
    #expect(!fixture.events.values.contains("permission"))
    #expect(fixture.service.status == .enabled)
    try fixture.expectOwnerFilesUnchanged()
}

@Test @MainActor func helperLocationCleanupFailureRetainsGrantedPermissionAndPausedBarrier() async throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    let outcome = await fixture.coordinator(cleanup: {
        throw BackendFailure(code: "automation_blocked", message: "Synthetic cleanup lease still active")
    }).authorize(expectedRevision: fixture.revision)
    #expect(outcome.evidence?.authorization == .authorized && outcome.evidence?.usableFix == true)
    #expect(!outcome.succeeded && outcome.failure?.message.contains("cleanup lease still active") == true)
    #expect(fixture.service.status == .notRegistered && !fixture.events.values.contains("enable"))
    let request = try #require(try fixture.gate.gate.control.manualRequest())
    #expect(try fixture.gate.gate.control.manualCompletion(for: request) == nil)
    try fixture.expectOwnerFilesUnchanged()
}

@Test(arguments: [false, true]) @MainActor
func helperLocationExplicitCleanupRetryPreservesTheOriginalServiceIntent(enabled: Bool) async throws {
    let fixture = try LocationHandoffFixture(enabled: enabled); defer { fixture.dispose() }
    fixture.service.beforeEnable = { try fixture.gate.gate.control.prepareForEnable() }
    var retained = false
    var cleanupCalls = 0
    let coordinator = fixture.coordinator(authorize: {
        retained = true
        return .init(authorization: .authorized, usableFix: true)
    }, cleanup: {
        cleanupCalls += 1
        if cleanupCalls == 1 { throw BackendFailure(code: "automation_blocked", message: "Synthetic cleanup still pending") }
        retained = false
    }, idle: {
        if retained { throw BackendFailure(code: "automation_blocked", message: "Synthetic owned retained request") }
    })
    let first = await coordinator.authorize(expectedRevision: fixture.revision)
    #expect(first.failure != nil && retained && fixture.service.status == .notRegistered)
    fixture.events.values = []
    let second = await coordinator.authorize(expectedRevision: fixture.revision)
    #expect(second.succeeded && !retained && cleanupCalls == 3)
    #expect(fixture.service.status == (enabled ? .enabled : .notRegistered))
    #expect(fixture.events.values == (enabled
        ? ["drain", "cleanup", "permission", "cleanup", "enable", "complete"]
        : ["drain", "cleanup", "permission", "cleanup", "complete"]))
    try fixture.expectOwnerFilesUnchanged()
}

private enum PendingHandoffChange: CaseIterable { case settings, installation, stop, registration }

@Test(arguments: PendingHandoffChange.allCases) @MainActor
private func helperLocationCleanupRetryRefusesAChangedHandoff(change: PendingHandoffChange) async throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    let coordinator = fixture.coordinator(cleanup: {
        throw BackendFailure(code: "automation_blocked", message: "Synthetic cleanup still pending")
    })
    #expect(await coordinator.authorize(expectedRevision: fixture.revision).failure != nil)
    let request = try fixture.gate.gate.control.manualRequest()
    var retryRevision = fixture.revision
    switch change {
    case .settings:
        var changed = try #require(try fixture.storage.loadRules())
        changed.globalEnabled = false
        retryRevision = try fixture.storage.saveRules(changed, expectedRevision: changed.revision).revision
    case .installation:
        fixture.identity = AutomationAppIdentity(appPath: fixture.identity.appPath, version: "0.12.3", build: "40",
            sourceSHA256: String(repeating: "d", count: 64), device: 1, inode: 5,
            backend: fixture.identity.backend, agent: fixture.identity.agent)
    case .stop: _ = try fixture.gate.gate.control.requestStop()
    case .registration: fixture.service.status = .enabled
    }
    let stop = try fixture.gate.gate.control.stopRequest()
    let status = fixture.service.status
    fixture.events.values = []
    let outcome = await coordinator.authorize(expectedRevision: retryRevision)
    #expect(outcome.failure != nil && !outcome.succeeded && fixture.events.values.isEmpty)
    #expect(fixture.service.status == status)
    #expect(try fixture.gate.gate.control.manualRequest() == request)
    #expect(try fixture.gate.gate.control.stopRequest() == stop)
    #expect(try Data(contentsOf: fixture.directory.appendingPathComponent("runtime.json")) == fixture.initialRuntime)
}

@Test @MainActor func helperLocationCancelDuringOwnedCleanupRetryFinishesWithoutFreshAuthorization() async throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    var cleanupCalls = 0
    let cleanup = LocationHandoffLatch()
    let coordinator = fixture.coordinator(cleanup: {
        cleanupCalls += 1
        if cleanupCalls == 1 { throw BackendFailure(code: "automation_blocked", message: "Synthetic cleanup still pending") }
        if cleanupCalls == 2 { await cleanup.wait() }
    })
    #expect(await coordinator.authorize(expectedRevision: fixture.revision).failure != nil)
    fixture.events.values = []
    let operation = Task { await coordinator.authorize(expectedRevision: fixture.revision) }
    try await waitForHandoff { cleanup.entered }
    coordinator.cancel()
    #expect(fixture.events.values == ["drain", "cleanup"])
    cleanup.release()
    let outcome = await operation.value
    #expect(outcome.cancelled && !outcome.succeeded && outcome.failure == nil)
    #expect(!fixture.events.values.contains("permission"))
    #expect(fixture.service.status == .enabled)
    try fixture.expectOwnerFilesUnchanged()
}

@Test @MainActor func helperLocationSettingsRacePreservesNewIntentAndDoesNotResumeOldService() async throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    let outcome = await fixture.coordinator(authorize: {
        var changed = try #require(try fixture.storage.loadRules())
        changed.globalEnabled = false
        _ = try fixture.storage.saveRules(changed, expectedRevision: changed.revision)
        return AutomationHelperLocationEvidence(authorization: .authorized, usableFix: true)
    }).authorize(expectedRevision: fixture.revision)
    #expect(outcome.failure != nil && !outcome.succeeded)
    #expect(try fixture.storage.loadRules()?.globalEnabled == false)
    #expect(fixture.service.status == .notRegistered && !fixture.events.values.contains("enable"))
    #expect(try Data(contentsOf: fixture.directory.appendingPathComponent("runtime.json")) == fixture.initialRuntime)
}

@Test @MainActor func helperLocationInstallationRaceLeavesSchedulingPaused() async throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    let outcome = await fixture.coordinator(authorize: {
        fixture.identity = AutomationAppIdentity(appPath: fixture.identity.appPath, version: "0.12.3", build: "40",
            sourceSHA256: String(repeating: "d", count: 64), device: 1, inode: 5,
            backend: fixture.identity.backend, agent: fixture.identity.agent)
        return AutomationHelperLocationEvidence(authorization: .authorized, usableFix: true)
    }).authorize(expectedRevision: fixture.revision)
    #expect(outcome.failure?.message.contains("installation changed") == true)
    #expect(fixture.service.status == .notRegistered && !fixture.events.values.contains("enable"))
    try fixture.expectOwnerFilesUnchanged()
}

@Test @MainActor func helperLocationResumeGuardRejectsASettingsChangeDuringStartup() async throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    fixture.service.beforeEnable = {
        var changed = try #require(try fixture.storage.loadRules())
        changed.autoUpdateLocation = true
        _ = try fixture.storage.saveRules(changed, expectedRevision: changed.revision)
    }
    let outcome = await fixture.coordinator().authorize(expectedRevision: fixture.revision)
    #expect(outcome.evidence?.authorization == .authorized && outcome.failure != nil)
    #expect(!outcome.succeeded && fixture.service.status == .notRegistered)
    #expect(try fixture.storage.loadRules()?.autoUpdateLocation == true)
}

@Test @MainActor func helperLocationFailurePreservesBothAuthorizationAndResumeErrors() async throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    fixture.service.enableFailure = BackendFailure(code: "automation_blocked", message: "Synthetic resume failure")
    let outcome = await fixture.coordinator(authorize: {
        throw BackendFailure(code: "helper_missing", message: "Synthetic permission helper failure", backupID: "synthetic-evidence")
    }).authorize(expectedRevision: fixture.revision)
    #expect(outcome.failure?.code == "helper_missing" && outcome.failure?.backupID == "synthetic-evidence")
    #expect(outcome.failure?.message.contains("permission helper failure") == true)
    #expect(outcome.failure?.message.contains("resume failure") == true)
    #expect(!outcome.succeeded)
    try fixture.expectOwnerFilesUnchanged()
}

@Test @MainActor func helperLocationOwnedFixVerificationFailurePreservesThePermissionResult() async throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    let outcome = await fixture.coordinator(authorize: {
        .init(authorization: .authorized, usableFix: true,
              verificationFailure: BackendFailure(code: "automation_blocked", message: "Synthetic fix binding changed"))
    }).authorize(expectedRevision: fixture.revision)
    #expect(outcome.evidence?.authorization == .authorized && outcome.evidence?.usableFix == true)
    #expect(!outcome.succeeded && outcome.failure?.message.contains("fix binding changed") == true)
    #expect(fixture.service.status == .enabled)
    try fixture.expectOwnerFilesUnchanged()
}

@Test @MainActor func helperLocationPreexistingRequestIsNotCleanedOrAllowedToDrainAnotherOwner() async throws {
    let fixture = try LocationHandoffFixture(enabled: false); defer { fixture.dispose() }
    let outcome = await fixture.coordinator(idle: {
        throw BackendFailure(code: "automation_blocked", message: "Synthetic foreign authorization request")
    }).authorize(expectedRevision: fixture.revision)
    #expect(outcome.failure != nil && fixture.events.values.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("manual-request.json").path))
    try fixture.expectOwnerFilesUnchanged()
}

@Test(arguments: [AutomationServiceStatus.notRegistered, .notFound]) @MainActor
func helperLocationDoesNotStartAnAlreadyStoppedServiceWithEnabledSettings(status: AutomationServiceStatus) async throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    fixture.service.status = status
    let outcome = await fixture.coordinator().authorize(expectedRevision: fixture.revision)
    #expect(outcome.succeeded && fixture.service.status == status)
    #expect(!fixture.events.values.contains("stop") && !fixture.events.values.contains("enable"))
    try fixture.expectOwnerFilesUnchanged()
}

@Test @MainActor func helperLocationDoesNotUndoAPreexistingStopBarrier() async throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    _ = try fixture.gate.gate.control.requestStop()
    let outcome = await fixture.coordinator().authorize(expectedRevision: fixture.revision)
    #expect(outcome.succeeded && fixture.service.status == .notRegistered)
    #expect(!fixture.events.values.contains("enable"))
    #expect(try fixture.gate.gate.control.stopRequest() != nil)
    try fixture.expectOwnerFilesUnchanged()
}

@Test(arguments: [AutomationServiceStatus.requiresApproval, .unknown]) @MainActor
func helperLocationApprovalOrUnknownServiceDoesNotStartHandoff(status: AutomationServiceStatus) async throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    fixture.service.status = status
    let outcome = await fixture.coordinator().authorize(expectedRevision: fixture.revision)
    #expect(outcome.failure != nil && fixture.events.values.isEmpty)
    #expect(fixture.service.status == status)
    #expect(try fixture.gate.gate.control.manualRequest() == nil)
    try fixture.expectOwnerFilesUnchanged()
}

@Test @MainActor func helperLocationNewStopDuringPermissionCannotBeClearedByRestore() async throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    let outcome = await fixture.coordinator(authorize: {
        _ = try fixture.gate.gate.control.requestStop()
        return AutomationHelperLocationEvidence(authorization: .authorized, usableFix: true)
    }).authorize(expectedRevision: fixture.revision)
    #expect(outcome.failure?.message.contains("newer stop request") == true)
    #expect(fixture.service.status == .notRegistered && !fixture.events.values.contains("enable"))
    let request = try #require(try fixture.gate.gate.control.manualRequest())
    #expect(try fixture.gate.gate.control.manualCompletion(for: request) == nil)
    #expect(try fixture.gate.gate.control.stopRequest() != nil)
    try fixture.expectOwnerFilesUnchanged()
}

@Test @MainActor func helperLocationNewStopBeforeCallerResumesIsNeverAdoptedAsOwned() async throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    let unregister = LocationHandoffLatch()
    fixture.service.beforeStopReturns = { await unregister.wait() }
    let coordinator = fixture.coordinator()
    let operation = Task { await coordinator.authorize(expectedRevision: fixture.revision) }
    try await waitForHandoff { unregister.entered }
    let original = try #require(try fixture.gate.gate.control.stopRequest())
    let newer = try fixture.gate.gate.control.requestStop()
    #expect(newer != original)
    unregister.release()
    let outcome = await operation.value
    #expect(outcome.failure?.message.contains("newer stop request") == true && !outcome.succeeded)
    #expect(fixture.events.values == ["drain", "stop", "abandon"])
    #expect(fixture.service.status == .notRegistered)
    #expect(try fixture.gate.gate.control.stopRequest() == newer)
    let request = try #require(try fixture.gate.gate.control.manualRequest())
    #expect(try fixture.gate.gate.control.manualCompletion(for: request) == nil)
    try fixture.expectOwnerFilesUnchanged()
}

@Test @MainActor func helperLocationMissingStopReceiptCannotAuthorizeRestoration() async throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    fixture.service.issueStop = { nil }
    let outcome = await fixture.coordinator().authorize(expectedRevision: fixture.revision)
    #expect(outcome.failure?.message.contains("verified stop request") == true && !outcome.succeeded)
    #expect(fixture.events.values == ["drain", "stop", "abandon"])
    let request = try #require(try fixture.gate.gate.control.manualRequest())
    #expect(try fixture.gate.gate.control.manualCompletion(for: request) == nil)
    try fixture.expectOwnerFilesUnchanged()
}

@Test @MainActor func helperLocationRestoreAllowsOnlyItsOwnStopToClear() async throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    fixture.service.beforeEnable = { try fixture.gate.gate.control.prepareForEnable() }
    let outcome = await fixture.coordinator().authorize(expectedRevision: fixture.revision)
    #expect(outcome.succeeded && fixture.service.status == .enabled)
    #expect(try fixture.gate.gate.control.stopRequest() == nil)
    try fixture.expectOwnerFilesUnchanged()
}

@Test @MainActor func helperLocationNewStopDuringRestorationIsPreserved() async throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    fixture.service.beforeEnable = { _ = try fixture.gate.gate.control.requestStop() }
    let outcome = await fixture.coordinator().authorize(expectedRevision: fixture.revision)
    #expect(outcome.failure?.message.contains("newer stop request") == true)
    #expect(fixture.service.status == .notRegistered && !outcome.succeeded)
    let request = try #require(try fixture.gate.gate.control.manualRequest())
    #expect(try fixture.gate.gate.control.manualCompletion(for: request) == nil)
    #expect(try fixture.gate.gate.control.stopRequest() != nil)
    try fixture.expectOwnerFilesUnchanged()
}

@MainActor private final class HandoffRecoveryRegistration: AutomationServiceRegistration {
    var status: AutomationServiceStatus = .enabled
    var registrations = 0
    var removals = 0
    func register() throws { registrations += 1; status = .enabled }
    func unregister() async throws { removals += 1; status = .notRegistered }
}

@Test(arguments: [false, true]) @MainActor
func helperLocationRealServiceRecoveryOwnsInternalStopTransitions(foreignStop: Bool) async throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    let registration = HandoffRecoveryRegistration()
    let service = AutomationService(rootURL: fixture.directory, registration: registration,
        inspectIdentity: { fixture.identity }, confirmNoWriters: {}, confirmNoLocationSetup: {},
        recovery: AutomationLaunchRecovery(policy: .init(initialWait: .zero, repairWait: .zero,
            reboundWait: .zero, pollInterval: .milliseconds(1))),
        requestStart: {
            let request = try #require(try fixture.gate.gate.control.manualRequest())
            #expect(try fixture.gate.gate.control.manualCompletion(for: request) == nil)
            #expect(try fixture.gate.gate.control.manualOwnerIsActive(for: request))
            fixture.completionDate = fixture.completionDate.addingTimeInterval(17)
            if foreignStop { _ = try fixture.gate.gate.control.requestStop() }
        }, inspectProcess: { _ in nil }, isReady: { _, _ in registration.registrations >= 2 })
    let coordinator = AutomationLocationAuthorizationCoordinator(
        readRules: { try fixture.storage.loadRules() }, inspectIdentity: { fixture.identity },
        readStop: { try fixture.gate.gate.control.stopRequest() }, service: service,
        manualSelection: fixture.gate,
        authorizeHelper: { .init(authorization: .authorized, usableFix: true) },
        cleanAuthorization: {}, confirmAuthorizationIdle: {}, now: { fixture.completionDate })
    let outcome = await coordinator.authorize(expectedRevision: fixture.revision)
    let request = try #require(try fixture.gate.gate.control.manualRequest())
    if foreignStop {
        #expect(!outcome.succeeded && outcome.failure?.message.contains("stop intent changed") == true)
        #expect(registration.registrations == 1 && service.status == .notRegistered)
        #expect(try fixture.gate.gate.control.manualCompletion(for: request) == nil)
        #expect(try fixture.gate.gate.control.stopRequest() != nil)
    } else {
        #expect(outcome.succeeded && service.launchPhase == .running)
        #expect(registration.registrations == 2 && registration.removals == 2)
        #expect(try fixture.gate.gate.control.manualCompletion(for: request)?.completedAt == fixture.completionDate)
        #expect(try fixture.gate.gate.control.stopRequest() == nil)
    }
    try fixture.expectOwnerFilesUnchanged()
}

@MainActor private final class HelperSetupMainProvider: AutomationLocationProviding {
    var authorization = AutomationLocationAuthorization.authorized
    var requests = 0
    func request(allowAuthorizationPrompt: Bool) async -> AutomationLocationUpdate {
        requests += 1; return .failed("A hidden manager request is not allowed")
    }
    func cancel() {}
}

@Test @MainActor func helperSetupNeverUsesMainPermissionOrOverwritesDisplayedCoordinates() throws {
    let provider = HelperSetupMainProvider()
    let form = AutomationLocationFormModel(provider: provider)
    form.coordinate = .init(latitude: 12, longitude: 34)
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    form.updatedAt = date
    #expect(!form.automaticPermissionAllowed)
    let token = try #require(form.beginAutomaticSetup())
    #expect(provider.requests == 0 && form.automaticBusy)
    let outcome = AutomationLocationSetupOutcome(evidence: .init(authorization: .authorized, usableFix: true))
    #expect(form.finishAutomaticSetup(outcome, token: token))
    #expect(form.automaticPermissionAllowed && !form.automaticBusy)
    #expect(form.coordinate == .init(latitude: 12, longitude: 34) && form.updatedAt == date)
    #expect(provider.requests == 0)
    form.receiveAutomaticState(AutomationLocationState(status: .denied, lastAttemptAt: date), savedLocation: nil,
                               backgroundExpected: true, now: date)
    #expect(form.automaticAuthorizationDenied && form.manualEntryAllowed && !form.automaticPermissionAllowed)
}

@Test @MainActor func helperSetupCancelledOrOldEditorIntentCannotEnableANewDraft() throws {
    let form = AutomationLocationFormModel(provider: HelperSetupMainProvider())
    let first = try #require(form.beginAutomaticSetup())
    form.cancelAutomaticIntent()
    #expect(form.automaticBusy)
    let success = AutomationLocationSetupOutcome(evidence: .init(authorization: .authorized, usableFix: true))
    #expect(!form.finishAutomaticSetup(success, token: first))
    #expect(!form.automaticBusy)
    let second = try #require(form.beginAutomaticSetup())
    #expect(!form.finishAutomaticSetup(success, token: first) && form.automaticBusy)
    #expect(form.finishAutomaticSetup(success, token: second))
}

@Test @MainActor func helperSetupShowsOwnedFixOnlyAfterSuccessfulCurrentIntent() throws {
    let form = AutomationLocationFormModel(provider: HelperSetupMainProvider())
    let fix = AutomationLocationFix(latitude: 1.25, longitude: 2.5, timestamp: Date(),
        horizontalAccuracy: 150, systemTimeZoneID: TimeZone.current.identifier)
    let successful = AutomationLocationSetupOutcome(evidence: .init(authorization: .authorized, usableFix: true, fix: fix))
    let cancelled = try #require(form.beginAutomaticSetup())
    form.cancelAutomaticIntent()
    #expect(!form.finishAutomaticSetup(successful, token: cancelled) && form.coordinate == nil)
    let failed = try #require(form.beginAutomaticSetup())
    var incomplete = successful
    incomplete.failure = BackendFailure(code: "automation_blocked", message: "Synthetic restore failure")
    #expect(!form.finishAutomaticSetup(incomplete, token: failed) && form.coordinate == nil)
    let current = try #require(form.beginAutomaticSetup())
    #expect(form.finishAutomaticSetup(successful, token: current))
    #expect(form.coordinate == .init(latitude: 1.25, longitude: 2.5) && form.updatedAt == fix.timestamp)
    #expect(form.timeZoneIdentifier == fix.systemTimeZoneID)
}

@Test @MainActor func helperSetupDoesNotApplyAnExpiredOwnedFix() throws {
    let form = AutomationLocationFormModel(provider: HelperSetupMainProvider())
    let token = try #require(form.beginAutomaticSetup())
    let fix = AutomationLocationFix(latitude: 1.25, longitude: 2.5, timestamp: Date().addingTimeInterval(-600),
        horizontalAccuracy: 150, systemTimeZoneID: TimeZone.current.identifier)
    let result = AutomationLocationSetupOutcome(evidence: .init(authorization: .authorized, usableFix: true, fix: fix))
    #expect(form.finishAutomaticSetup(result, token: token))
    #expect(form.coordinate == nil && form.automaticError != nil && !form.automaticBusy)
}

@MainActor private final class EditorLocationAuthorization: AutomationLocationAuthorizationCoordinating {
    let latch = LocationHandoffLatch()
    var cancels = 0
    func authorize(expectedRevision: UInt64?) async -> AutomationLocationSetupOutcome {
        await latch.wait()
        return AutomationLocationSetupOutcome(evidence: .init(authorization: .authorized, usableFix: true))
    }
    func cancel() { cancels += 1 }
}

private actor NoLocationHandoffBackend: WallpaperBackend {
    var calls = 0
    func performRequest(_ arguments: [String], expectedCommand: String,
             progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        calls += 1
        throw BackendFailure(code: "internal_error", message: "Permission setup must not invoke a wallpaper operation")
    }
}

@Test @MainActor func helperSetupDismissalKeepsLibraryBusyUntilSafeCompletionAndIgnoresLateResult() async throws {
    let fixture = try LocationHandoffFixture(enabled: false); defer { fixture.dispose() }
    let authorizer = EditorLocationAuthorization(), backend = NoLocationHandoffBackend()
    let library = AppStore(client: backend)
    let model = AutomationViewModel(directory: fixture.directory, service: fixture.service,
        manualSelection: fixture.gate, locationAuthorization: authorizer)
    model.refresh()
    var received = false
    let operation = try #require(model.authorizeLocation(library: library) { _ in received = true })
    #expect(library.operationActive && !library.mayMutate)
    #expect(model.authorizeLocation(library: library) { _ in Issue.record("A second setup was accepted") } == nil)
    try await waitForHandoff { authorizer.latch.entered }
    model.dismissLocationEditor()
    #expect(authorizer.cancels == 1 && model.busy && library.operationActive)
    #expect(model.locationEditor == nil)
    authorizer.latch.release()
    await operation.value
    #expect(!received && !model.busy && !library.operationActive)
    #expect(await backend.calls == 0)
    try fixture.expectOwnerFilesUnchanged()
}

@Test @MainActor func helperStatusInspectionFailureClearsPreviouslyRunningStateWithoutMutations() throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    let model = AutomationViewModel(directory: fixture.directory, service: fixture.service,
        manualSelection: fixture.gate, locationAuthorization: EditorLocationAuthorization())
    model.refresh()
    #expect(model.loaded)
    model.agentRunning = true; model.agentUnavailable = false
    let malformed = Data("synthetic invalid session".utf8)
    try malformed.write(to: fixture.directory.appendingPathComponent("agent-session.json"))
    model.refreshStatus()
    #expect(!model.agentRunning && model.agentUnavailable && model.failure != nil)
    #expect(fixture.events.values.isEmpty)
    #expect(try Data(contentsOf: fixture.directory.appendingPathComponent("agent-session.json")) == malformed)
    try fixture.expectOwnerFilesUnchanged()
}

@Test @MainActor func quittingCancelsOnlyAuthorizationIntentAndWaitsForOuterCleanup() async throws {
    let fixture = try LocationHandoffFixture(enabled: false); defer { fixture.dispose() }
    let authorizer = EditorLocationAuthorization(), backend = NoLocationHandoffBackend()
    var replies = 0, received = false
    let library = AppStore(client: backend, completeDeferredQuit: { replies += 1 })
    let model = AutomationViewModel(directory: fixture.directory, service: fixture.service,
        manualSelection: fixture.gate, locationAuthorization: authorizer)
    model.refresh()
    let operation = try #require(model.authorizeLocation(library: library) { _ in received = true })
    try await waitForHandoff { authorizer.latch.entered }
    let delegate = PhontoAppDelegate(); delegate.store = library; delegate.automation = model
    delegate.quitAlertResponse = { _ in .alertFirstButtonReturn }
    #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
    #expect(authorizer.cancels == 1 && library.quitPending && model.busy && library.operationActive && replies == 0)
    #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
    #expect(authorizer.cancels == 1)
    authorizer.latch.release(); await operation.value
    #expect(!received && !model.busy && !library.operationActive && replies == 1)
    library.finishDeferredQuit(); #expect(replies == 1)
    #expect(await backend.calls == 0)
    try fixture.expectOwnerFilesUnchanged()
}

@Test(arguments: ["quit", "dismiss", "cancel", "cancel-task"]) @MainActor
func authorizationCancelledBeforeTaskStartsNeverEntersTheCoordinator(action: String) async throws {
    let fixture = try LocationHandoffFixture(enabled: true); defer { fixture.dispose() }
    let backend = NoLocationHandoffBackend(), coordinator = fixture.coordinator()
    var replies = 0
    var received: AutomationLocationSetupOutcome?
    let library = AppStore(client: backend, completeDeferredQuit: { replies += 1 })
    let model = AutomationViewModel(directory: fixture.directory, service: fixture.service,
        manualSelection: fixture.gate, locationAuthorization: coordinator)
    model.refresh()
    let operation = try #require(model.authorizeLocation(library: library) { received = $0 })
    // Deliberately do not yield: the coordinator has not begun running and
    // would discard cancel() without the outer model's retained intent.
    switch action {
    case "quit":
        let delegate = PhontoAppDelegate(); delegate.store = library; delegate.automation = model
        delegate.quitAlertResponse = { _ in .alertFirstButtonReturn }
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
    case "dismiss": model.dismissLocationEditor()
    case "cancel": model.cancelLocationAuthorization()
    default: operation.cancel()
    }
    #expect(model.busy && library.operationActive && fixture.events.values.isEmpty && replies == 0)
    await operation.value
    #expect(fixture.events.values.isEmpty && fixture.service.status == .enabled)
    #expect(!model.busy && !model.locationAuthorizationActive && !library.operationActive)
    #expect(replies == (action == "quit" ? 1 : 0))
    if action == "cancel" || action == "cancel-task" {
        #expect(received?.cancelled == true && received?.succeeded == false)
    } else { #expect(received == nil) }
    #expect(try fixture.gate.gate.control.manualRequest() == nil)
    #expect(await backend.calls == 0)
    try fixture.expectOwnerFilesUnchanged()
}
