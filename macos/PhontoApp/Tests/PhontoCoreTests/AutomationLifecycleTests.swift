import Foundation
import Darwin
import Testing
@testable import PhontoCore

private struct AutomationLifecycleFixture {
    let root: URL
    let app: URL
    var state: URL { root.appendingPathComponent("state/automation") }
    init() throws {
        let fm = FileManager.default
        root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("phonto-automation-lifecycle-\(UUID().uuidString)")
        app = root.appendingPathComponent("Phonto.app")
        try fm.createDirectory(at: app.appendingPathComponent("Contents/Helpers"), withIntermediateDirectories: true)
        try fm.createDirectory(at: app.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": UninstallFiles.bundleID, "CFBundleExecutable": "PhontoManager", "CFBundleShortVersionString": "0.11.0", "CFBundleVersion": "35"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        let manifest = ["source_sha256": String(repeating: "a", count: 64), "app_version": "0.11.0", "app_build": "35"]
        try JSONSerialization.data(withJSONObject: manifest).write(to: app.appendingPathComponent("Contents/Resources/BuildManifest.json"))
        for name in ["phonto", "PhontoAutomationAgent"] {
            let file = app.appendingPathComponent("Contents/Helpers/" + name)
            try Data("synthetic fixture; never execute".utf8).write(to: file)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
    }
    func identity() throws -> AutomationAppIdentity { try AutomationInstallation.inspectAppIdentity(appURL: app, verifySignature: false) }
    func dispose() { try? FileManager.default.removeItem(at: root) }
}

@MainActor private final class FixtureAutomationRegistration: AutomationServiceRegistration {
    var status: AutomationServiceStatus
    var unregisterCount = 0
    var registerCount = 0
    var statusAfterRegister = AutomationServiceStatus.enabled
    init(_ status: AutomationServiceStatus) { self.status = status }
    func register() throws { registerCount += 1; status = statusAfterRegister }
    func unregister() async throws { unregisterCount += 1; status = .notRegistered }
}

@MainActor private final class FixtureProbeLocation: AutomationLocationProviding {
    var authorization = AutomationLocationAuthorization.authorized
    var requests = 0
    var prompting = false
    var timestamp: Date?
    func request(allowAuthorizationPrompt: Bool) async -> AutomationLocationUpdate {
        requests += 1; prompting = allowAuthorizationPrompt
        return .fix(AutomationLocationFix(latitude: 12.345, longitude: 67.891, timestamp: timestamp ?? Date().addingTimeInterval(0.001),
            horizontalAccuracy: 2000, systemTimeZoneID: "Etc/UTC"))
    }
    func cancel() {}
}

@Test @MainActor func manualSelectionWaitsForCurrentAgentAndCompletesOnlyItsOwnBarrier() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let gate = AutomationManualSelectionGate(rootURL: fixture.state,
        confirmNoWriters: { Issue.record("A live agent must acknowledge the manual request") })
    let session = try gate.control.publishSession(identity: fixture.identity())
    let acknowledgment = Task { @MainActor in
        try await Task.sleep(for: .milliseconds(20))
        let request = try #require(try gate.control.manualRequest())
        #expect(try gate.control.manualOwnerIsActive(for: request))
        #expect(try gate.control.manualCompletion(for: request) == nil)
        try gate.control.acknowledgeManual(request, session: session)
    }
    let request = try await gate.begin(purpose: .locationAuthorization)
    try await acknowledgment.value
    let date = Date()
    try gate.complete(request, at: date)
    #expect(try gate.control.manualCompletion(for: request)?.completedAt == date)
    #expect(try !gate.control.manualOwnerIsActive(for: request))
    #expect(throws: BackendFailure.self) { try gate.complete(request) }
}

@Test @MainActor func manualSelectionWithoutAgentRequiresNoWriterProofAndRetainsAbandonedEvidence() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    var checks = 0
    let gate = AutomationManualSelectionGate(rootURL: fixture.state, confirmNoWriters: { checks += 1 })
    let request = try await gate.begin(purpose: .locationAuthorization)
    #expect(checks == 1)
    gate.abandon()
    #expect(try gate.control.manualRequest() == request)
    #expect(try gate.control.manualCompletion(for: request) == nil)
    let blocked = AutomationManualSelectionGate(rootURL: fixture.state,
        confirmNoWriters: { throw AutomationInstallation.failure("An orphaned writer may still be active") })
    await #expect(throws: BackendFailure.self) { try await blocked.begin(purpose: .locationAuthorization) }
    #expect(try gate.control.manualRequest() == request)
}

@Test @MainActor func manualSelectionRejectsConcurrentOwnersAndChangedAgentSessions() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let gate = AutomationManualSelectionGate(rootURL: fixture.state, confirmNoWriters: {})
    _ = try gate.control.publishSession(identity: fixture.identity())
    let replacement = Task { @MainActor in
        try await Task.sleep(for: .milliseconds(20))
        let competing = AutomationManualSelectionGate(rootURL: fixture.state, confirmNoWriters: {})
        await #expect(throws: BackendFailure.self) { try await competing.begin(purpose: .locationAuthorization) }
        _ = try gate.control.publishSession(identity: fixture.identity())
    }
    await #expect(throws: BackendFailure.self) { try await gate.begin(purpose: .locationAuthorization) }
    try await replacement.value
    let request = try #require(try gate.control.manualRequest())
    #expect(try gate.control.manualCompletion(for: request) == nil)
}

@Test @MainActor func manualSelectionCanUseGlobalStopAcknowledgmentOnlyWithWriterProof() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    var checked = false
    let gate = AutomationManualSelectionGate(rootURL: fixture.state, confirmNoWriters: { checked = true })
    let session = try gate.control.publishSession(identity: fixture.identity())
    let stop = try gate.control.requestStop()
    try gate.control.acknowledgeStop(stop, session: session)
    let request = try await gate.begin(purpose: .locationAuthorization)
    #expect(checked)
    try gate.complete(request)
}

@MainActor private func authorizeFixtureProbe(_ service: AutomationLocationProbeService,
    identity: AutomationAppIdentity, root: URL, now: Date = Date()) async throws -> UUID {
    let nonce = try service.beginAuthorization(managerPID: 12345, managerLaunchDate: now, now: now)
    try await AutomationLocationProbeService.runAuthorizationHelper(identity: identity, requestID: nonce,
        helper: .init(pid: 54321, launchDate: now), helperBundleIdentifier: AutomationInstallation.agentBundleID,
        directory: root, provider: FixtureProbeLocation(), activate: {}, processIsRunning: { _ in true })
    return nonce
}

@Test @MainActor func locationProbeWaitsForBothProducerExitsAndRecordsNoCoordinates() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let root = fixture.root.appendingPathComponent("isolated-probe")
    let registration = FixtureAutomationRegistration(.notRegistered), identity = try fixture.identity()
    let service = AutomationLocationProbeService(appURL: fixture.app, rootURL: root,
        registration: registration, inspectIdentity: { identity }, confirmIdle: {}, maintenanceStateRoot: fixture.root.appendingPathComponent("maintenance-state"))
    #expect(!service.requiresCleanup)
    let nonce = try await authorizeFixtureProbe(service, identity: identity, root: root)
    #expect(service.requiresCleanup)
    #expect(try service.readAuthorizationResult()?.authorization == "authorized")
    _ = try service.prepareAuthorizedProbe(requestID: nonce, processIsRunning: { _ in false })
    let provider = FixtureProbeLocation()
    var managerRunning = true, authorizerRunning = true
    let helper = Task { @MainActor in
        try await AutomationLocationProbeService.runHelper(identity: identity, directory: root,
            provider: provider, processIsRunning: { $0.pid == 12345 ? managerRunning : authorizerRunning })
    }
    try await Task.sleep(for: .milliseconds(30))
    #expect(provider.requests == 0)
    managerRunning = false
    try await Task.sleep(for: .milliseconds(210))
    #expect(provider.requests == 0)
    authorizerRunning = false
    try await helper.value
    let result = try #require(try service.readResult())
    #expect(result.requestID == nonce && result.managerExited && result.authorizationHelperExited && result.usableFix && result.newSample)
    #expect(provider.requests == 1 && !provider.prompting)
    let text = try String(contentsOf: root.appendingPathComponent("result.json"), encoding: .utf8)
    #expect(!text.contains("latitude") && !text.contains("longitude") && !text.contains("12.345") && !text.contains("67.891"))
    await #expect(throws: BackendFailure.self) {
        try await AutomationLocationProbeService.runHelper(identity: identity, directory: root,
            provider: provider, processIsRunning: { _ in false })
    }
    #expect(provider.requests == 1)
    try await service.unregisterAndClean()
    #expect(registration.unregisterCount == 1 && !FileManager.default.fileExists(atPath: root.path))
    #expect(!service.requiresCleanup)
}

@Test @MainActor func locationProbeRequiresHelperAuthorizationAndKnownProducerExit() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let root = fixture.root.appendingPathComponent("isolated-probe")
    let registration = FixtureAutomationRegistration(.notRegistered), identity = try fixture.identity()
    let service = AutomationLocationProbeService(appURL: fixture.app, rootURL: root,
        registration: registration, inspectIdentity: { identity }, confirmIdle: {}, maintenanceStateRoot: fixture.root.appendingPathComponent("maintenance-state"))
    let nonce = try service.beginAuthorization(managerPID: 12345, managerLaunchDate: Date())
    #expect(throws: BackendFailure.self) { try service.prepareAuthorizedProbe(requestID: nonce, processIsRunning: { _ in false }) }
    #expect(registration.registerCount == 0)
    let provider = FixtureProbeLocation()
    var activated = false
    await #expect(throws: BackendFailure.self) {
        try await AutomationLocationProbeService.runAuthorizationHelper(identity: identity, requestID: nonce,
            helper: .init(pid: 54321, launchDate: Date()), helperBundleIdentifier: AutomationInstallation.agentBundleID,
            directory: root, provider: provider, activate: { activated = true }, processIsRunning: { _ in nil })
    }
    #expect(!activated && provider.requests == 0)
    try await AutomationLocationProbeService.runAuthorizationHelper(identity: identity, requestID: nonce,
        helper: .init(pid: 54321, launchDate: Date()), helperBundleIdentifier: AutomationInstallation.agentBundleID,
        directory: root, provider: provider, activate: { activated = true }, processIsRunning: { _ in true })
    #expect(activated && provider.requests == 1 && provider.prompting)
    #expect(throws: BackendFailure.self) { try service.prepareAuthorizedProbe(requestID: nonce, processIsRunning: { _ in true }) }
    #expect(throws: BackendFailure.self) { try service.prepareAuthorizedProbe(requestID: nonce, processIsRunning: { _ in nil }) }
    _ = try service.prepareAuthorizedProbe(requestID: nonce, processIsRunning: { _ in false })
    try await AutomationLocationProbeService.runHelper(identity: identity, directory: root,
        provider: provider, processIsRunning: { _ in nil })
    #expect(provider.requests == 1)
    #expect(try service.readResult()?.reason == "producer_identity_unavailable")
    try Data("preserve".utf8).write(to: root.appendingPathComponent("unknown"))
    await #expect(throws: BackendFailure.self) { try await service.unregisterAndClean() }
    #expect(service.status == .notRegistered && service.requiresCleanup)
    #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("ticket.json").path))
}

@Test @MainActor func locationProbeRejectsExpiredTicketAndChangedInstallation() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let root = fixture.root.appendingPathComponent("isolated-probe")
    let identity = try fixture.identity(), registration = FixtureAutomationRegistration(.notRegistered)
    let service = AutomationLocationProbeService(appURL: fixture.app, rootURL: root,
        registration: registration, inspectIdentity: { identity }, confirmIdle: {}, maintenanceStateRoot: fixture.root.appendingPathComponent("maintenance-state"))
    let nonce = try await authorizeFixtureProbe(service, identity: identity, root: root)
    _ = try service.prepareAuthorizedProbe(requestID: nonce, processIsRunning: { _ in false })
    let provider = FixtureProbeLocation()
    await #expect(throws: BackendFailure.self) {
        try await AutomationLocationProbeService.runHelper(identity: identity, directory: root,
            provider: provider, processIsRunning: { _ in false }, now: { Date().addingTimeInterval(301) })
    }
    try Data("changed".utf8).write(to: fixture.app.appendingPathComponent("Contents/Helpers/phonto"))
    let changed = try fixture.identity()
    await #expect(throws: BackendFailure.self) {
        try await AutomationLocationProbeService.runHelper(identity: changed, directory: root,
            provider: provider, processIsRunning: { _ in false })
    }
    #expect(provider.requests == 0)
}

@Test @MainActor func locationProbeRetainsAnUnapprovedTicketUntilExplicitCleanup() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let root = fixture.root.appendingPathComponent("isolated-probe")
    let identity = try fixture.identity(), registration = FixtureAutomationRegistration(.notRegistered)
    registration.statusAfterRegister = .requiresApproval
    let service = AutomationLocationProbeService(appURL: fixture.app, rootURL: root,
        registration: registration, inspectIdentity: { identity }, confirmIdle: {}, maintenanceStateRoot: fixture.root.appendingPathComponent("maintenance-state"))
    let nonce = try await authorizeFixtureProbe(service, identity: identity, root: root)
    #expect(throws: BackendFailure.self) { try service.prepareAuthorizedProbe(requestID: nonce, processIsRunning: { _ in false }) }
    #expect(service.status == .requiresApproval && service.requiresCleanup)
    registration.status = .notFound
    #expect(try service.hasRetainedState())
    try await service.unregisterAndClean()
    #expect(try !service.hasRetainedState())
}

@Test @MainActor func locationAuthorizationRejectsCancellationReplayAndWrongHelperIdentity() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let root = fixture.root.appendingPathComponent("isolated-probe")
    let identity = try fixture.identity(), registration = FixtureAutomationRegistration(.notRegistered)
    let service = AutomationLocationProbeService(appURL: fixture.app, rootURL: root,
        registration: registration, inspectIdentity: { identity }, confirmIdle: {}, maintenanceStateRoot: fixture.root.appendingPathComponent("maintenance-state"))
    let nonce = try service.beginAuthorization(managerPID: 12345, managerLaunchDate: Date())
    let provider = FixtureProbeLocation(), producer = AutomationLocationProducer(pid: 54321, launchDate: Date())
    await #expect(throws: BackendFailure.self) {
        try await AutomationLocationProbeService.runAuthorizationHelper(identity: identity, requestID: nonce,
            helper: producer, helperBundleIdentifier: UninstallFiles.bundleID, directory: root,
            provider: provider, activate: {}, processIsRunning: { _ in true })
    }
    try await AutomationLocationProbeService.runAuthorizationHelper(identity: identity, requestID: nonce,
        helper: producer, helperBundleIdentifier: AutomationInstallation.agentBundleID, directory: root,
        provider: provider, activate: {}, processIsRunning: { _ in true })
    await #expect(throws: BackendFailure.self) {
        try await AutomationLocationProbeService.runAuthorizationHelper(identity: identity, requestID: nonce,
            helper: producer, helperBundleIdentifier: AutomationInstallation.agentBundleID, directory: root,
            provider: provider, activate: {}, processIsRunning: { _ in true })
    }
    #expect(provider.requests == 1)
    try service.cancelAuthorization(requestID: nonce)
    #expect(throws: BackendFailure.self) { try service.prepareAuthorizedProbe(requestID: nonce, processIsRunning: { _ in false }) }
    try await service.unregisterAndClean()
    let cancelled = try service.beginAuthorization(managerPID: 12345, managerLaunchDate: Date())
    try service.cancelAuthorization(requestID: cancelled)
    await #expect(throws: BackendFailure.self) {
        try await AutomationLocationProbeService.runAuthorizationHelper(identity: identity, requestID: cancelled,
            helper: producer, helperBundleIdentifier: AutomationInstallation.agentBundleID, directory: root,
            provider: provider, activate: {}, processIsRunning: { _ in true })
    }
    #expect(provider.requests == 1)
}

@Test @MainActor func locationProbeKeepsUsableCacheDistinctFromNewBackgroundSample() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let root = fixture.root.appendingPathComponent("isolated-probe")
    let identity = try fixture.identity(), registration = FixtureAutomationRegistration(.notRegistered)
    let service = AutomationLocationProbeService(appURL: fixture.app, rootURL: root,
        registration: registration, inspectIdentity: { identity }, confirmIdle: {}, maintenanceStateRoot: fixture.root.appendingPathComponent("maintenance-state"))
    let nonce = try await authorizeFixtureProbe(service, identity: identity, root: root)
    _ = try service.prepareAuthorizedProbe(requestID: nonce, processIsRunning: { _ in false })
    let provider = FixtureProbeLocation()
    provider.timestamp = Date().addingTimeInterval(-10)
    try await AutomationLocationProbeService.runHelper(identity: identity, directory: root, provider: provider,
        processIsRunning: { _ in false })
    let result = try #require(try service.readResult())
    #expect(result.usableFix && !result.newSample && result.reason == "cached_sample_only")
}

@Test @MainActor func locationProbeCleanupSupportsV1ButDoesNotExecuteIt() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let root = fixture.root.appendingPathComponent("isolated-probe")
    let service = AutomationLocationProbeService(appURL: fixture.app, rootURL: root,
        registration: FixtureAutomationRegistration(.notRegistered), inspectIdentity: { try fixture.identity() }, confirmIdle: {}, maintenanceStateRoot: fixture.root.appendingPathComponent("maintenance-state"))
    _ = try service.beginAuthorization(managerPID: 12345, managerLaunchDate: Date())
    try Data("{\"version\":1}".utf8).write(to: root.appendingPathComponent("ticket.json"))
    await #expect(throws: (any Error).self) {
        try await AutomationLocationProbeService.runHelper(identity: fixture.identity(), directory: root,
            provider: FixtureProbeLocation(), processIsRunning: { _ in false })
    }
    try await service.unregisterAndClean()
    #expect(!service.requiresCleanup)
}

@Test func automationIdentityRejectsAChangedBackendBeforeAWrite() throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let identity = try fixture.identity()
    try AutomationInstallation.validate(identity)
    try Data("new backend".utf8).write(to: fixture.app.appendingPathComponent("Contents/Helpers/phonto"))
    #expect(throws: BackendFailure.self) { try AutomationInstallation.validate(identity) }
}

@Test func automationAppLocationUsesTheActualBundledExecutableShape() throws {
    let path = URL(fileURLWithPath: "/synthetic/Phonto.app/Contents/Helpers/PhontoAutomationAgent")
    #expect(try AutomationInstallation.appURL(forAgentExecutable: path).path == "/synthetic/Phonto.app")
    for invalid in ["/synthetic/PhontoAutomationAgent", "/synthetic/Phonto.app/Contents/MacOS/PhontoAutomationAgent"] {
        #expect(throws: BackendFailure.self) {
            try AutomationInstallation.appURL(forAgentExecutable: URL(fileURLWithPath: invalid))
        }
    }
}

@Test func automationStopAcknowledgmentIsBoundToRequestAndAgentInstance() throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let control = AutomationControl(rootURL: fixture.state), identity = try fixture.identity()
    let original = try control.publishSession(identity: identity)
    let request = try control.requestStop()
    try control.acknowledgeStop(request, session: original)
    #expect(try control.hasAcknowledgment(for: request, installation: identity))
    _ = try control.publishSession(identity: identity)
    #expect(try !control.hasAcknowledgment(for: request, installation: identity))
    let next = try control.requestStop()
    #expect(try !control.hasAcknowledgment(for: next, installation: identity))
    #expect(try control.stopRequest()?.requestID == next.requestID)
}

@Test @MainActor func automationStopTimeoutNeverUnregistersAnUndrainedAgent() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let identity = try fixture.identity(), registration = FixtureAutomationRegistration(.enabled)
    let service = AutomationService(rootURL: fixture.state, appURL: fixture.app, registration: registration,
        inspectIdentity: { identity }, confirmNoWriters: { Issue.record("A live agent must acknowledge instead of using the inactive fallback") })
    _ = try service.control.publishSession(identity: identity)
    await #expect(throws: BackendFailure.self) { try await service.stopAndUnregister(timeout: .milliseconds(1)) }
    #expect(registration.unregisterCount == 0)
    #expect(try service.control.stopRequest() != nil)
}

@Test @MainActor func automationUnapprovedServiceCanStopOnlyAfterNoWriterProof() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let identity = try fixture.identity(), registration = FixtureAutomationRegistration(.requiresApproval)
    var checked = false
    let service = AutomationService(rootURL: fixture.state, appURL: fixture.app, registration: registration,
        inspectIdentity: { identity }, confirmNoWriters: { checked = true })
    try await service.stopAndUnregister()
    #expect(checked && registration.unregisterCount == 1 && service.status == .notRegistered)
    #expect(try service.control.stopRequest() != nil)
}

@Test @MainActor func automationStopWaitsForTheCurrentSessionToDrain() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let identity = try fixture.identity(), registration = FixtureAutomationRegistration(.enabled)
    let service = AutomationService(rootURL: fixture.state, appURL: fixture.app, registration: registration,
        inspectIdentity: { identity }, confirmNoWriters: { Issue.record("Unexpected inactive fallback") },
        inspectProcess: { _ in nil })
    let session = try service.control.publishSession(identity: identity)
    let acknowledgment = Task { @MainActor in
        try await Task.sleep(for: .milliseconds(30))
        #expect(registration.unregisterCount == 0)
        let request = try #require(try service.control.stopRequest())
        try service.control.acknowledgeStop(request, session: session)
    }
    try await service.stopAndUnregister()
    try await acknowledgment.value
    #expect(registration.unregisterCount == 1)
}

@Test(.timeLimit(.minutes(1))) @MainActor
func automationStopWaitsForNaturalProcessExitAndLeaseReleaseAfterUnregister() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let control = AutomationControl(rootURL: fixture.state)
    let session = try control.publishSession(identity: fixture.identity())
    let process = try #require(session.process)
    let descriptor = open(fixture.state.appendingPathComponent("agent.lock").path,
                          O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    try #require(descriptor >= 0)
    defer { _ = flock(descriptor, LOCK_UN); close(descriptor) }
    try #require(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
    let registration = FixtureAutomationRegistration(.enabled)
    final class StopState { var completed = false }
    let state = StopState()
    var processExited = false, inspections = 0
    let service = AutomationService(rootURL: fixture.state, registration: registration,
        confirmNoWriters: { Issue.record("The live fixture must acknowledge drainage") },
        inspectProcess: { _ in inspections += 1; return processExited ? nil : process })
    let exit = Task { @MainActor in
        while try control.stopRequest() == nil { await Task.yield() }
        let request = try #require(try control.stopRequest())
        try control.acknowledgeStop(request, session: session)
        while registration.unregisterCount == 0 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(20))
        #expect(!state.completed)
        processExited = true
        try await Task.sleep(for: .milliseconds(120))
        #expect(!state.completed)
        #expect(!FileManager.default.fileExists(atPath: fixture.state.appendingPathComponent("service-state.json").path))
        _ = flock(descriptor, LOCK_UN)
    }
    try await service.stopAndUnregister(timeout: .seconds(2))
    state.completed = true
    try await exit.value
    #expect(processExited && inspections >= 2 && registration.unregisterCount == 1)
    #expect(FileManager.default.fileExists(atPath: fixture.state.appendingPathComponent("service-state.json").path))
}

@Test(arguments: ["process", "moved-process", "lease", "inspection"]) @MainActor
func automationStopDoesNotReportCompletionWithoutExitEvidence(blocker: String) async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let control = AutomationControl(rootURL: fixture.state)
    let session = try control.publishSession(identity: fixture.identity())
    let process = try #require(session.process)
    var descriptor: Int32 = -1
    if blocker == "lease" {
        descriptor = open(fixture.state.appendingPathComponent("agent.lock").path,
                          O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        try #require(descriptor >= 0)
        try #require(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
    }
    defer { if descriptor >= 0 { _ = flock(descriptor, LOCK_UN); close(descriptor) } }
    let registration = FixtureAutomationRegistration(.enabled)
    let service = AutomationService(rootURL: fixture.state, registration: registration,
        confirmNoWriters: { Issue.record("The live fixture must acknowledge drainage") },
        inspectProcess: { _ in
            if blocker == "inspection" { throw AutomationInstallation.failure("Fixture process inspection unavailable") }
            if blocker == "moved-process" {
                return AutomationProcessIdentity(pid: process.pid, userID: process.userID,
                    startSeconds: process.startSeconds, startMicroseconds: process.startMicroseconds,
                    executablePath: process.executablePath + ".moved")
            }
            return blocker == "process" ? process : nil
        })
    let acknowledgment = Task { @MainActor in
        while try control.stopRequest() == nil { await Task.yield() }
        let request = try #require(try control.stopRequest())
        try control.acknowledgeStop(request, session: session)
    }
    await #expect(throws: BackendFailure.self) { try await service.stopAndUnregister(timeout: .milliseconds(200)) }
    try await acknowledgment.value
    #expect(registration.status == .notRegistered && registration.unregisterCount == 1)
    #expect(try control.stopRequest() != nil)
    #expect(!FileManager.default.fileExists(atPath: fixture.state.appendingPathComponent("service-state.json").path))
}

@Test @MainActor func automationStopDoesNotWaitForAReusedPID() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let control = AutomationControl(rootURL: fixture.state)
    let session = try control.publishSession(identity: fixture.identity())
    let process = try #require(session.process)
    let replacement = AutomationProcessIdentity(pid: process.pid, userID: process.userID,
        startSeconds: process.startSeconds + 1, startMicroseconds: process.startMicroseconds,
        executablePath: process.executablePath)
    let registration = FixtureAutomationRegistration(.enabled)
    let service = AutomationService(rootURL: fixture.state, registration: registration,
        confirmNoWriters: { Issue.record("The original session must acknowledge drainage") },
        inspectProcess: { _ in replacement })
    let acknowledgment = Task { @MainActor in
        while try control.stopRequest() == nil { await Task.yield() }
        let request = try #require(try control.stopRequest())
        try control.acknowledgeStop(request, session: session)
    }
    try await service.stopAndUnregister(timeout: .seconds(1))
    try await acknowledgment.value
    #expect(registration.unregisterCount == 1)
}

@Test @MainActor func automationInactiveFallbackRejectsUncertainWriterInspection() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let identity = try fixture.identity(), registration = FixtureAutomationRegistration(.enabled)
    let service = AutomationService(rootURL: fixture.state, appURL: fixture.app, registration: registration,
        inspectIdentity: { identity }, confirmNoWriters: { throw AutomationInstallation.failure("inspection unavailable") })
    await #expect(throws: BackendFailure.self) { try await service.stopAndUnregister() }
    #expect(registration.unregisterCount == 0)
}

@Test @MainActor func automationAlreadyUnregisteredStillChecksForOrphanedWriters() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let registration = FixtureAutomationRegistration(.notRegistered)
    let service = AutomationService(rootURL: fixture.state, appURL: fixture.app, registration: registration,
        confirmNoWriters: { throw AutomationInstallation.failure("An orphaned writer is still running") })
    await #expect(throws: BackendFailure.self) { try await service.stopAndUnregister() }
    #expect(try service.control.stopRequest() != nil)
    #expect(!FileManager.default.fileExists(atPath: fixture.state.appendingPathComponent("service-state.json").path))
}

@Test @MainActor func automationFirstRegistrationCanDiagnoseNotFoundWithoutUnregistering() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let identity = try fixture.identity(), registration = FixtureAutomationRegistration(.notFound)
    var writersChecked = false
    _ = try AutomationStore(directory: fixture.state).saveRules(AutomationDocument(globalEnabled: true), expectedRevision: nil)
    let service = AutomationService(rootURL: fixture.state, appURL: fixture.app, registration: registration,
        inspectIdentity: { identity }, confirmNoWriters: { writersChecked = true },
        confirmNoLocationSetup: {},
        requestStart: { throw AutomationInstallation.failure("Healthy fixture must not request a native start") },
        isReady: { _, _ in true })
    try await service.enable()
    #expect(writersChecked && registration.registerCount == 1 && registration.unregisterCount == 0)
    #expect(service.status == .enabled)
    #expect(try service.control.stopRequest() == nil)
}

@Test @MainActor func automationNotFoundDoesNotBypassPayloadValidation() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let registration = FixtureAutomationRegistration(.notFound)
    let service = AutomationService(rootURL: fixture.state, appURL: fixture.app, registration: registration,
        inspectIdentity: { throw BackendFailure(code: "automation_blocked", message: "Synthetic invalid payload") },
        confirmNoWriters: {}, confirmNoLocationSetup: {})
    await #expect(throws: BackendFailure.self) { try await service.enable() }
    #expect(registration.registerCount == 0 && registration.unregisterCount == 0)
}

@Test @MainActor func automationStopsTheRecordedSessionAfterItsAppMoves() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let identity = try fixture.identity(), registration = FixtureAutomationRegistration(.enabled)
    let service = AutomationService(rootURL: fixture.state, appURL: fixture.app, registration: registration,
        inspectIdentity: { throw AutomationInstallation.failure("The current app cannot be inspected") },
        confirmNoWriters: { Issue.record("The old running session must acknowledge") }, inspectProcess: { _ in nil })
    let oldSession = try service.control.publishSession(identity: identity)
    try FileManager.default.moveItem(at: fixture.app, to: fixture.root.appendingPathComponent("Moved.app"))
    let acknowledgment = Task { @MainActor in
        try await Task.sleep(for: .milliseconds(30))
        let request = try #require(try service.control.stopRequest())
        try service.control.acknowledgeStop(request, session: oldSession)
    }
    try await service.stopAndUnregister()
    try await acknowledgment.value
    #expect(registration.unregisterCount == 1 && service.status == .notRegistered)
}

@Test @MainActor func automationStopRejectsAReplacementSessionEvenWithMatchingAppBytes() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let identity = try fixture.identity(), registration = FixtureAutomationRegistration(.enabled)
    let service = AutomationService(rootURL: fixture.state, appURL: fixture.app, registration: registration,
        inspectIdentity: { identity }, confirmNoWriters: { Issue.record("Unexpected inactive fallback") })
    let original = try service.control.publishSession(identity: identity)
    let replacement = Task { @MainActor in
        try await Task.sleep(for: .milliseconds(30))
        let request = try #require(try service.control.stopRequest())
        let newer = try service.control.publishSession(identity: identity)
        #expect(newer.instanceID != original.instanceID)
        try service.control.acknowledgeStop(request, session: newer)
    }
    await #expect(throws: BackendFailure.self) { try await service.stopAndUnregister() }
    try await replacement.value
    #expect(registration.unregisterCount == 0 && service.status == .enabled)
    #expect(try service.control.stopRequest() != nil)
}

@Test @MainActor func automationInactiveStopDoesNotRequireAValidInstallation() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let registration = FixtureAutomationRegistration(.requiresApproval)
    var checked = false
    let service = AutomationService(rootURL: fixture.state, appURL: fixture.app, registration: registration,
        inspectIdentity: { throw AutomationInstallation.failure("The app was rebuilt or removed") },
        confirmNoWriters: { checked = true })
    try FileManager.default.removeItem(at: fixture.app)
    try await service.stopAndUnregister()
    #expect(checked && registration.unregisterCount == 1)
}

@Test @MainActor func automationAlreadyUnregisteredDrainsWithoutUnregisteringAgain() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let identity = try fixture.identity(), registration = FixtureAutomationRegistration(.notRegistered)
    let service = AutomationService(rootURL: fixture.state, appURL: fixture.app, registration: registration,
        inspectIdentity: { throw AutomationInstallation.failure("Stop must not inspect the bundle") },
        confirmNoWriters: { Issue.record("A live session must drain") }, inspectProcess: { _ in nil })
    let session = try service.control.publishSession(identity: identity)
    let acknowledgment = Task { @MainActor in
        try await Task.sleep(for: .milliseconds(30))
        let request = try #require(try service.control.stopRequest())
        try service.control.acknowledgeStop(request, session: session)
    }
    try await service.stopAndUnregister()
    try await acknowledgment.value
    #expect(registration.unregisterCount == 0)
    #expect(FileManager.default.fileExists(atPath: fixture.state.appendingPathComponent("service-state.json").path))
}

@Test @MainActor func locationAuthorizationRejectsExpiredOrWrongOwnerBeforeActivation() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let root = fixture.root.appendingPathComponent("isolated-probe"), identity = try fixture.identity()
    let service = AutomationLocationProbeService(appURL: fixture.app, rootURL: root,
        registration: FixtureAutomationRegistration(.notRegistered), inspectIdentity: { identity }, confirmIdle: {}, maintenanceStateRoot: fixture.root.appendingPathComponent("maintenance-state"))
    let expired = try service.beginAuthorization(managerPID: 12345, managerLaunchDate: Date(), now: Date().addingTimeInterval(-361))
    let provider = FixtureProbeLocation()
    var activated = false
    await #expect(throws: BackendFailure.self) {
        try await AutomationLocationProbeService.runAuthorizationHelper(identity: identity, requestID: expired,
            helper: .init(pid: 54321, launchDate: Date()), helperBundleIdentifier: AutomationInstallation.agentBundleID,
            directory: root, provider: provider, activate: { activated = true }, processIsRunning: { _ in true })
    }
    try await service.unregisterAndClean()
    let wrongOwner = try service.beginAuthorization(managerPID: 12345, managerLaunchDate: Date())
    let path = root.appendingPathComponent("authorization-ticket.json")
    var record = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
    record["ownerUID"] = 999_999
    try JSONSerialization.data(withJSONObject: record).write(to: path)
    await #expect(throws: BackendFailure.self) {
        try await AutomationLocationProbeService.runAuthorizationHelper(identity: identity, requestID: wrongOwner,
            helper: .init(pid: 54321, launchDate: Date()), helperBundleIdentifier: AutomationInstallation.agentBundleID,
            directory: root, provider: provider, activate: { activated = true }, processIsRunning: { _ in true })
    }
    #expect(!activated && provider.requests == 0)
}

@Test @MainActor func locationAuthorizationCancellationAfterActivationCannotStartAPrompt() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let root = fixture.root.appendingPathComponent("isolated-probe"), identity = try fixture.identity()
    let registration = FixtureAutomationRegistration(.notRegistered)
    let service = AutomationLocationProbeService(appURL: fixture.app, rootURL: root,
        registration: registration, inspectIdentity: { identity }, confirmIdle: {}, maintenanceStateRoot: fixture.root.appendingPathComponent("maintenance-state"))
    let nonce = try service.beginAuthorization(managerPID: 12345, managerLaunchDate: Date())
    let provider = FixtureProbeLocation()
    var cancelled = false
    try await AutomationLocationProbeService.runAuthorizationHelper(identity: identity, requestID: nonce,
        helper: .init(pid: 54321, launchDate: Date()), helperBundleIdentifier: AutomationInstallation.agentBundleID,
        directory: root, provider: provider, activate: { cancelled = true },
        isCancellationRequested: { cancelled }, processIsRunning: { _ in true })
    #expect(provider.requests == 0 && registration.registerCount == 0)
    #expect(try service.readAuthorizationResult()?.reason == "authorization_cancelled")
}

@Test @MainActor func locationAuthorizationLeaseBlocksCleanupUntilItsProducerFinishes() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let root = fixture.root.appendingPathComponent("isolated-probe"), identity = try fixture.identity()
    let registration = FixtureAutomationRegistration(.notRegistered)
    let service = AutomationLocationProbeService(appURL: fixture.app, rootURL: root,
        registration: registration, inspectIdentity: { identity }, confirmIdle: {}, maintenanceStateRoot: fixture.root.appendingPathComponent("maintenance-state"))
    let nonce = try service.beginAuthorization(managerPID: 12345, managerLaunchDate: Date())
    var entered = false
    let task = Task { @MainActor in
        try await AutomationLocationProbeService.runAuthorizationHelper(identity: identity, requestID: nonce,
            helper: .init(pid: 54321, launchDate: Date()), helperBundleIdentifier: AutomationInstallation.agentBundleID,
            directory: root, provider: FixtureProbeLocation(), activate: {
                entered = true
                try await Task.sleep(for: .milliseconds(80))
            }, processIsRunning: { _ in true })
    }
    while !entered { await Task.yield() }
    await #expect(throws: BackendFailure.self) { try await service.unregisterAndClean(timeout: .zero) }
    #expect(registration.unregisterCount == 0 && service.requiresCleanup)
    try await task.value
    try await service.unregisterAndClean()
    #expect(!service.requiresCleanup)
}


@Test @MainActor func locationAuthorizationRefusesMaintenanceAndHeldBackendLeaseWithoutPublishing() async throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let root = fixture.root.appendingPathComponent("isolated-probe"), identity = try fixture.identity()
    let maintenance = fixture.root.appendingPathComponent("maintenance-state")
    try FileManager.default.createDirectory(at: maintenance, withIntermediateDirectories: true)
    let marker = maintenance.appendingPathComponent("maintenance.json")
    let bytes = Data("retained maintenance evidence".utf8)
    try bytes.write(to: marker)
    var inspected = false
    let service = AutomationLocationProbeService(appURL: fixture.app, rootURL: root,
        registration: FixtureAutomationRegistration(.notRegistered), inspectIdentity: { inspected = true; return identity },
        confirmIdle: {}, maintenanceStateRoot: maintenance)
    #expect(throws: BackendFailure.self) { try service.beginAuthorization(managerPID: 12345, managerLaunchDate: Date()) }
    #expect(!inspected && !FileManager.default.fileExists(atPath: root.path))
    #expect(try Data(contentsOf: marker) == bytes)
    try FileManager.default.removeItem(at: marker)
    let fd = open(maintenance.appendingPathComponent("operation.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    #expect(fd >= 0)
    defer { if fd >= 0 { close(fd) } }
    #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
    #expect(throws: BackendFailure.self) { try service.beginAuthorization(managerPID: 12345, managerLaunchDate: Date()) }
    #expect(!inspected && !FileManager.default.fileExists(atPath: root.path))
}

@Test @MainActor func locationAuthorizationPublishesWhileHoldingBackendMaintenanceLease() throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let root = fixture.root.appendingPathComponent("isolated-probe"), identity = try fixture.identity()
    let maintenance = fixture.root.appendingPathComponent("maintenance-state")
    var leaseObserved = false, productionLeaseObserved = false
    let service = AutomationLocationProbeService(appURL: fixture.app, rootURL: root,
        registration: FixtureAutomationRegistration(.notRegistered), inspectIdentity: {
            let fd = open(maintenance.appendingPathComponent("operation.lock").path, O_RDWR | O_CLOEXEC)
            defer { if fd >= 0 { close(fd) } }
            leaseObserved = fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) != 0
            let agent = open(maintenance.appendingPathComponent("automation/agent.lock").path, O_RDWR | O_CLOEXEC)
            defer { if agent >= 0 { close(agent) } }
            productionLeaseObserved = agent >= 0 && flock(agent, LOCK_EX | LOCK_NB) != 0
            return identity
        }, confirmIdle: {}, maintenanceStateRoot: maintenance)
    _ = try service.beginAuthorization(managerPID: 12345, managerLaunchDate: Date())
    #expect(leaseObserved && productionLeaseObserved && FileManager.default.fileExists(atPath: root.appendingPathComponent("authorization-ticket.json").path))
    let fd = open(maintenance.appendingPathComponent("operation.lock").path, O_RDWR | O_CLOEXEC)
    defer { if fd >= 0 { close(fd) } }
    #expect(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0)
}

@Test @MainActor func locationAuthorizationCannotPublishAfterProductionAcquiresItsLease() throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let root = fixture.root.appendingPathComponent("isolated-probe"), identity = try fixture.identity()
    let maintenance = fixture.root.appendingPathComponent("maintenance-state")
    let automation = maintenance.appendingPathComponent("automation")
    try FileManager.default.createDirectory(at: automation, withIntermediateDirectories: true)
    let descriptor = open(automation.appendingPathComponent("agent.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    #expect(descriptor >= 0)
    defer { if descriptor >= 0 { close(descriptor) } }
    #expect(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
    let service = AutomationLocationProbeService(appURL: fixture.app, rootURL: root,
        registration: FixtureAutomationRegistration(.notRegistered), inspectIdentity: { identity }, confirmIdle: {},
        maintenanceStateRoot: maintenance)
    #expect(throws: BackendFailure.self) { try service.beginAuthorization(managerPID: 12345, managerLaunchDate: Date()) }
    #expect(!FileManager.default.fileExists(atPath: root.path))
}

@Test @MainActor func locationStartupGuardRejectsAuthorizationPublishedAfterAnEarlierEntryCheck() throws {
    let fixture = try AutomationLifecycleFixture(); defer { fixture.dispose() }
    let root = fixture.root.appendingPathComponent("isolated-probe"), identity = try fixture.identity()
    let maintenance = fixture.root.appendingPathComponent("maintenance-state")
    // This models an executable-entry observation that becomes stale before
    // production acquires its authoritative agent lease.
    try AutomationLocationProbeService.requireNoRetainedState(directory: root)
    let service = AutomationLocationProbeService(appURL: fixture.app, rootURL: root,
        registration: FixtureAutomationRegistration(.notRegistered), inspectIdentity: { identity }, confirmIdle: {},
        maintenanceStateRoot: maintenance)
    _ = try service.beginAuthorization(managerPID: 12345, managerLaunchDate: Date())
    let descriptor = open(maintenance.appendingPathComponent("automation/agent.lock").path, O_RDWR | O_CLOEXEC)
    #expect(descriptor >= 0)
    defer { if descriptor >= 0 { close(descriptor) } }
    #expect(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
    // This is the shared guard called by production after taking agent.lock,
    // before publishSession or coordinator construction can change any state.
    #expect(throws: BackendFailure.self) { try AutomationLocationProbeService.requireNoRetainedState(directory: root) }
    #expect(!FileManager.default.fileExists(atPath: maintenance.appendingPathComponent("automation/agent-session.json").path))
}

@Test func locationOwnedLeaseReleaseDoesNotWaitForAnInheritedDescriptor() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("phonto-lease-release-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("probe.lock").path
    let owner = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    try #require(owner >= 0)
    try #require(flock(owner, LOCK_EX | LOCK_NB) == 0)
    #expect(fcntl(owner, F_GETFD) & FD_CLOEXEC != 0)
    // dup models the shared open-file description inherited across fork before
    // close-on-exec is applied. The owner's release must not await its lifetime.
    let inherited = dup(owner)
    try #require(inherited >= 0)
    defer { close(inherited) }
    releaseAutomationLocationLease(owner)
    let next = open(path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
    try #require(next >= 0)
    defer { close(next) }
    #expect(flock(next, LOCK_EX | LOCK_NB) == 0)
    _ = flock(next, LOCK_UN)
}
