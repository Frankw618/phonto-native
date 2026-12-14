import Darwin
import Foundation
import Testing
@testable import PhontoCore

private struct ProbeRecoveryFixture {
    let root: URL
    let app: URL
    let probe: URL
    let maintenance: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("phonto-probe-recovery-\(UUID().uuidString)")
        app = root.appendingPathComponent("Phonto.app")
        probe = root.appendingPathComponent("probe")
        maintenance = root.appendingPathComponent("maintenance")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Helpers"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": UninstallFiles.bundleID, "CFBundleExecutable": "PhontoManager",
                    "CFBundleShortVersionString": "0.11.0", "CFBundleVersion": "35"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        try JSONSerialization.data(withJSONObject: ["source_sha256": String(repeating: "a", count: 64),
            "app_version": "0.11.0", "app_build": "35"])
            .write(to: app.appendingPathComponent("Contents/Resources/BuildManifest.json"))
        for name in ["phonto", "PhontoAutomationAgent"] {
            let file = app.appendingPathComponent("Contents/Helpers/" + name)
            try Data("synthetic fixture; never execute".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
    }

    func identity() throws -> AutomationAppIdentity {
        try AutomationInstallation.inspectAppIdentity(appURL: app, verifySignature: false)
    }
    func process(path: String? = nil, pid: Int32 = 24680) -> AutomationProcessIdentity {
        AutomationProcessIdentity(pid: pid, userID: getuid(), startSeconds: 100, startMicroseconds: 20,
            executablePath: path ?? app.appendingPathComponent("Contents/Helpers/PhontoAutomationAgent").path)
    }
    func write<T: Encodable>(_ value: T, name: String) throws {
        try JSONEncoder().encode(value).write(to: probe.appendingPathComponent(name), options: .atomic)
    }
    func publishStartup(requestID: UUID, process: AutomationProcessIdentity? = nil) throws {
        try write(ProbeNonce(version: 2, requestID: requestID), name: "consumed.json")
        try write(AutomationLocationProbeStartup(version: 2, requestID: requestID, ownerUID: getuid(),
            installation: identity(), process: process ?? self.process(),
            helperBundleIdentifier: AutomationInstallation.agentBundleID, startedAt: Date()), name: "started.json")
    }
    func dispose() { try? FileManager.default.removeItem(at: root) }
}

private struct ProbeNonce: Codable { let version: Int; let requestID: UUID }

@MainActor private final class ProbeRecoveryRegistration: AutomationServiceRegistration {
    var status: AutomationServiceStatus = .notRegistered
    var registrations = 0
    var unregistrations = 0
    var onRegister: (() throws -> Void)?
    var onUnregister: (() async throws -> Void)?
    func register() throws {
        registrations += 1; status = .enabled
        try onRegister?()
    }
    func unregister() async throws {
        unregistrations += 1
        try await onUnregister?()
        status = .notRegistered
    }
}

@MainActor private final class ProbeRecoveryClock {
    var time: Duration = .zero
    var onSleep: (() throws -> Void)?
    func recovery() -> AutomationLaunchRecovery {
        AutomationLaunchRecovery(policy: .init(initialWait: .milliseconds(3), repairWait: .milliseconds(3),
            reboundWait: .milliseconds(3), pollInterval: .milliseconds(1)),
            now: { self.time }, sleep: { duration in
                try self.onSleep?()
                self.time += duration
            })
    }
}

@MainActor private final class ProbeRecoveryLocation: AutomationLocationProviding {
    var authorization = AutomationLocationAuthorization.authorized
    var requests = 0
    var update: AutomationLocationUpdate?
    var onRequest: (() -> Void)?
    func request(allowAuthorizationPrompt: Bool) async -> AutomationLocationUpdate {
        requests += 1
        onRequest?()
        if let update { return update }
        return .fix(.init(latitude: 10, longitude: 20, timestamp: Date(),
            horizontalAccuracy: 100, systemTimeZoneID: "Etc/UTC"))
    }
    func cancel() {}
}

@MainActor private func makeProbeService(_ fixture: ProbeRecoveryFixture,
    registration: ProbeRecoveryRegistration, clock: ProbeRecoveryClock,
    requestStart: @escaping () async throws -> Void = {},
    processRunning: @escaping (AutomationProcessIdentity) throws -> Bool = { _ in true },
    confirmIdle: @escaping () throws -> Void = {},
    authorizationPIDRunning: ((Int32) -> Bool?)? = nil,
    startupInspector: (@MainActor () async throws -> AutomationAppIdentity)? = nil,
    startupMetadata: (() throws -> Data)? = nil) throws -> AutomationLocationProbeService {
    return AutomationLocationProbeService(appURL: fixture.app, rootURL: fixture.probe,
        registration: registration, inspectIdentity: { try fixture.identity() },
        inspectStartupIdentity: startupInspector, inspectStartupMetadata: startupMetadata, confirmIdle: confirmIdle,
        maintenanceStateRoot: fixture.maintenance, launchRecovery: clock.recovery(),
        requestProbeStart: requestStart, startupProcessIsRunning: processRunning,
        authorizationPIDIsRunning: authorizationPIDRunning)
}

@MainActor private func prepareProbe(_ fixture: ProbeRecoveryFixture,
    service: AutomationLocationProbeService) async throws -> UUID {
    let nonce = try service.beginAuthorization(managerPID: 12345, managerLaunchDate: Date())
    try await AutomationLocationProbeService.runAuthorizationHelper(identity: fixture.identity(), requestID: nonce,
        helper: .init(pid: 54321, launchDate: Date()), helperBundleIdentifier: AutomationInstallation.agentBundleID,
        directory: fixture.probe, provider: ProbeRecoveryLocation(), activate: {}, processIsRunning: { _ in true })
    return try service.prepareAuthorizedProbe(requestID: nonce, processIsRunning: { _ in false })
}

private let probeProducers: @Sendable (AutomationLocationProducer) -> Bool? = { $0.pid == 12345 }

@Test @MainActor func probeStartupPollsUseMetadataAndAcceptOnlyAfterFinalFullCheck() async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    var fullChecks = 0, polls = 0
    let service = try makeProbeService(fixture, registration: registration, clock: clock,
        startupInspector: { fullChecks += 1; await Task.yield(); return try fixture.identity() },
        startupMetadata: { try AutomationStartupIdentity.fingerprint(fixture.app) })
    let nonce = try await prepareProbe(fixture, service: service)
    clock.onSleep = { polls += 1; if polls == 2 { try fixture.publishStartup(requestID: nonce) } }
    try await service.ensureProbeStarted(requestID: nonce, processIsRunning: probeProducers)
    #expect(fullChecks == 2 && polls == 2 && registration.unregistrations == 0)
}

@Test @MainActor func probeStartupFinalAsyncCheckRevalidatesCancellationEvidence() async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    var fullChecks = 0
    var requestID: UUID?
    let service = try makeProbeService(fixture, registration: registration, clock: clock,
        startupInspector: {
            fullChecks += 1
            await Task.yield()
            if fullChecks == 2 { try fixture.write(ProbeNonce(version: 2, requestID: requestID!), name: "cancelled.json") }
            return try fixture.identity()
        }, startupMetadata: { try AutomationStartupIdentity.fingerprint(fixture.app) })
    let nonce = try await prepareProbe(fixture, service: service); requestID = nonce
    try fixture.publishStartup(requestID: nonce)
    await #expect(throws: BackendFailure.self) {
        try await service.ensureProbeStarted(requestID: nonce, processIsRunning: probeProducers)
    }
    #expect(fullChecks == 2 && registration.unregistrations == 0)
    #expect(FileManager.default.fileExists(atPath: fixture.probe.appendingPathComponent("cancelled.json").path))
}

@Test @MainActor func probeCancellationDuringInitialAsyncInspectionKeepsItsOwnedBarrier() async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    var release: CheckedContinuation<Void, Never>?
    let service = try makeProbeService(fixture, registration: registration, clock: clock,
        startupInspector: {
            await withCheckedContinuation { release = $0 }
            return try fixture.identity()
        }, startupMetadata: { try AutomationStartupIdentity.fingerprint(fixture.app) })
    let nonce = try await prepareProbe(fixture, service: service)
    let operation = Task { try await service.ensureProbeStarted(requestID: nonce, processIsRunning: probeProducers) }
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while release == nil, ContinuousClock.now < deadline { await Task.yield() }
    let continuation = try #require(release)
    operation.cancel(); continuation.resume()
    await #expect(throws: CancellationError.self) { try await operation.value }
    let cancelled = try JSONDecoder().decode(ProbeNonce.self, from: Data(contentsOf: fixture.probe.appendingPathComponent("cancelled.json")))
    #expect(cancelled.requestID == nonce && registration.unregistrations == 0)
}

@Test @MainActor func probeStartupRequiresRealMatchingEvidenceWithoutRecoveryWhenHealthy() async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    var starts = 0, phases: [AutomationLaunchPhase] = []
    let service = try makeProbeService(fixture, registration: registration, clock: clock, requestStart: { starts += 1 })
    let nonce = try await prepareProbe(fixture, service: service)
    try fixture.publishStartup(requestID: nonce)
    try await service.ensureProbeStarted(requestID: nonce, processIsRunning: probeProducers, phaseChanged: { phases.append($0) })
    #expect(phases == [.starting, .running])
    #expect(starts == 0 && registration.registrations == 1 && registration.unregistrations == 0)
    try await service.unregisterAndClean()
    #expect(!FileManager.default.fileExists(atPath: fixture.probe.path))
}

@Test @MainActor func probeStartupRecoversOnceOnlyBeforeTicketConsumption() async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    var starts = 0
    let service = try makeProbeService(fixture, registration: registration, clock: clock, requestStart: { starts += 1 })
    let nonce = try await prepareProbe(fixture, service: service)
    let original = try Data(contentsOf: fixture.probe.appendingPathComponent("ticket.json"))
    registration.onRegister = { try fixture.publishStartup(requestID: nonce) }
    try await service.ensureProbeStarted(requestID: nonce, processIsRunning: probeProducers)
    #expect(starts == 1 && registration.registrations == 2 && registration.unregistrations == 1)
    #expect(try Data(contentsOf: fixture.probe.appendingPathComponent("ticket.json")) == original)
    #expect(!FileManager.default.fileExists(atPath: fixture.probe.appendingPathComponent("result.json").path))
}

@Test @MainActor func probeStartupFailureIsBoundedAndRetainsEvidence() async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    var starts = 0
    let service = try makeProbeService(fixture, registration: registration, clock: clock, requestStart: { starts += 1 })
    let nonce = try await prepareProbe(fixture, service: service)
    await #expect(throws: BackendFailure.self) {
        try await service.ensureProbeStarted(requestID: nonce, processIsRunning: probeProducers)
    }
    #expect(starts == 1 && registration.registrations == 2 && registration.unregistrations == 1)
    #expect(try service.hasRetainedState())
    #expect(!FileManager.default.fileExists(atPath: fixture.probe.appendingPathComponent("consumed.json").path))
}

@Test @MainActor func probeStartupDoesNotReplayConsumedOrDeadHelperRequests() async throws {
    for completedResponse in [false, true] {
        let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
        let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
        var starts = 0
        let service = try makeProbeService(fixture, registration: registration, clock: clock,
            requestStart: { starts += 1 }, processRunning: { _ in false })
        let nonce = try await prepareProbe(fixture, service: service)
        if completedResponse { try fixture.publishStartup(requestID: nonce) }
        else { try fixture.write(ProbeNonce(version: 2, requestID: nonce), name: "consumed.json") }
        await #expect(throws: BackendFailure.self) {
            try await service.ensureProbeStarted(requestID: nonce, processIsRunning: probeProducers)
        }
        #expect(starts == 0 && registration.unregistrations == 0 && registration.registrations == 1)
        #expect(try service.hasRetainedState())
    }
}

@Test @MainActor func probeStartupRejectsMismatchedProcessPathAndNonce() async throws {
    for wrongPath in [false, true] {
        let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
        let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
        var starts = 0
        let service = try makeProbeService(fixture, registration: registration, clock: clock, requestStart: { starts += 1 })
        let nonce = try await prepareProbe(fixture, service: service)
        try fixture.publishStartup(requestID: wrongPath ? nonce : UUID(),
            process: fixture.process(path: wrongPath ? "/different/PhontoAutomationAgent" : nil))
        await #expect(throws: BackendFailure.self) {
            try await service.ensureProbeStarted(requestID: nonce, processIsRunning: probeProducers)
        }
        #expect(starts == 0 && registration.unregistrations == 0)
    }
}

@Test @MainActor func probeStartupRefusesUnsafeWriterProofBeforeScopedStart() async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    var blocked = false, starts = 0
    let service = try makeProbeService(fixture, registration: registration, clock: clock,
        requestStart: { starts += 1 }, confirmIdle: {
            if blocked { throw AutomationInstallation.failure("Synthetic writer remains active") }
        })
    let nonce = try await prepareProbe(fixture, service: service)
    blocked = true
    await #expect(throws: BackendFailure.self) {
        try await service.ensureProbeStarted(requestID: nonce, processIsRunning: probeProducers)
    }
    #expect(starts == 0 && registration.unregistrations == 0)
}

@Test @MainActor func probeStartupCancellationPreservesTicketAndDoesNotRebind() async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    var starts = 0
    let service = try makeProbeService(fixture, registration: registration, clock: clock, requestStart: { starts += 1 })
    let nonce = try await prepareProbe(fixture, service: service)
    clock.onSleep = { throw CancellationError() }
    await #expect(throws: CancellationError.self) {
        try await service.ensureProbeStarted(requestID: nonce, processIsRunning: probeProducers)
    }
    let cancellation = try JSONDecoder().decode(ProbeNonce.self,
        from: Data(contentsOf: fixture.probe.appendingPathComponent("cancelled.json")))
    #expect(cancellation.requestID == nonce)
    #expect(starts == 0 && registration.unregistrations == 0 && registration.registrations == 1)
}

@Test @MainActor func probeStartupRejectsInstallationReplacementDuringWaiting() async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    var starts = 0
    let service = try makeProbeService(fixture, registration: registration, clock: clock, requestStart: { starts += 1 })
    let nonce = try await prepareProbe(fixture, service: service)
    clock.onSleep = {
        try Data("replacement".utf8).write(to: fixture.app.appendingPathComponent("Contents/Helpers/phonto"))
    }
    await #expect(throws: BackendFailure.self) {
        try await service.ensureProbeStarted(requestID: nonce, processIsRunning: probeProducers)
    }
    #expect(starts == 0 && registration.unregistrations == 0)
}

@Test @MainActor func probeHelperReportsEntryBeforeWaitingForProducerExitOrLocation() async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    let service = try makeProbeService(fixture, registration: registration, clock: clock)
    let nonce = try await prepareProbe(fixture, service: service)
    let provider = ProbeRecoveryLocation()
    var managerRunning = true
    let helper = Task { @MainActor in
        try await AutomationLocationProbeService.runHelper(identity: fixture.identity(), directory: fixture.probe,
            provider: provider, processIsRunning: { $0.pid == 12345 && managerRunning },
            captureProcess: { fixture.process() })
    }
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while try service.readStartup() == nil {
        try #require(ContinuousClock.now < deadline)
        await Task.yield()
    }
    try await service.ensureProbeStarted(requestID: nonce, processIsRunning: probeProducers)
    #expect(provider.requests == 0)
    #expect(try service.readStartup()?.process == fixture.process())
    managerRunning = false
    try await helper.value
    #expect(provider.requests == 1)
    #expect(try service.readResult()?.managerExited == true)
    try await service.unregisterAndClean()
}

@Test @MainActor func probeCancellationStopsConsumedHelperWithoutReplayingOrLocating() async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    let service = try makeProbeService(fixture, registration: registration, clock: clock)
    let nonce = try await prepareProbe(fixture, service: service)
    let provider = ProbeRecoveryLocation()
    let helper = Task { @MainActor in
        try await AutomationLocationProbeService.runHelper(identity: fixture.identity(), directory: fixture.probe,
            provider: provider, processIsRunning: probeProducers, captureProcess: { fixture.process() })
    }
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while try service.readStartup() == nil {
        try #require(ContinuousClock.now < deadline)
        await Task.yield()
    }
    try service.cancelAuthorization(requestID: nonce)
    try await helper.value
    let result = try #require(try service.readResult())
    #expect(result.reason == "probe_cancelled" && !result.usableFix && !result.newSample)
    #expect(provider.requests == 0 && registration.registrations == 1 && registration.unregistrations == 0)
    try await service.unregisterAndClean()
}

@Test @MainActor func probeCancellationRejectsFreshFixReturnedBeforeMonitorRuns() async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    let service = try makeProbeService(fixture, registration: registration, clock: clock)
    let nonce = try await prepareProbe(fixture, service: service)
    let provider = ProbeRecoveryLocation(), requestTime = Date()
    provider.update = .fix(.init(latitude: 10, longitude: 20,
        timestamp: requestTime.addingTimeInterval(1), horizontalAccuracy: 100, systemTimeZoneID: "Etc/UTC"))
    var cancellation: Result<Void, Error>?
    provider.onRequest = { cancellation = Result { try service.cancelAuthorization(requestID: nonce) } }
    try await AutomationLocationProbeService.runHelper(identity: fixture.identity(), directory: fixture.probe,
        provider: provider, processIsRunning: { _ in false }, captureProcess: { fixture.process() }, now: { requestTime })
    try #require(cancellation).get()
    let result = try #require(try service.readResult())
    #expect(result.reason == "probe_cancelled" && !result.usableFix && !result.newSample)
    #expect(result.sampleAt == requestTime.addingTimeInterval(1))
    #expect(provider.requests == 1 && registration.registrations == 1 && registration.unregistrations == 0)
    try await service.unregisterAndClean()
}

@Test(arguments: ["expired", "replaced", "malformed"])
@MainActor func probeHelperRejectsFreshFixAfterTicketBecomesInvalid(change: String) async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    let service = try makeProbeService(fixture, registration: registration, clock: clock)
    _ = try await prepareProbe(fixture, service: service)
    let ticket = try JSONDecoder().decode(AutomationLocationProbeTicket.self,
        from: Data(contentsOf: fixture.probe.appendingPathComponent("ticket.json")))
    let provider = ProbeRecoveryLocation()
    var currentTime = Date(), mutation: Result<Void, Error>?
    provider.onRequest = {
        mutation = Result {
            if change == "expired" {
                currentTime = ticket.expiresAt.addingTimeInterval(1)
            } else if change == "replaced" {
                try fixture.write(AutomationLocationProbeTicket(version: ticket.version, requestID: UUID(),
                    ownerUID: ticket.ownerUID, installation: ticket.installation, manager: ticket.manager,
                    authorizationHelper: ticket.authorizationHelper, createdAt: ticket.createdAt,
                    expiresAt: ticket.expiresAt), name: "ticket.json")
            } else {
                try Data("invalid ticket".utf8).write(to: fixture.probe.appendingPathComponent("ticket.json"))
            }
            provider.update = .fix(.init(latitude: 10, longitude: 20,
                timestamp: currentTime.addingTimeInterval(1), horizontalAccuracy: 100, systemTimeZoneID: "Etc/UTC"))
        }
    }
    try await AutomationLocationProbeService.runHelper(identity: fixture.identity(), directory: fixture.probe,
        provider: provider, processIsRunning: { _ in false }, captureProcess: { fixture.process() }, now: { currentTime })
    try #require(mutation).get()
    let result = try #require(try service.readResult())
    #expect(result.reason == (change == "expired" ? "probe_expired" : "probe_state_changed"))
    #expect(!result.usableFix && !result.newSample && provider.requests == 1)
    #expect(registration.registrations == 1 && registration.unregistrations == 0)
}

@Test @MainActor func probeRecoveryHoldsItsLeaseAcrossUnregister() async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    let service = try makeProbeService(fixture, registration: registration, clock: clock)
    let nonce = try await prepareProbe(fixture, service: service)
    registration.onUnregister = {
        let descriptor = open(fixture.probe.appendingPathComponent("probe.lock").path, O_RDWR | O_CLOEXEC)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        #expect(flock(descriptor, LOCK_EX | LOCK_NB) != 0)
        #expect(errno == EWOULDBLOCK || errno == EAGAIN)
    }
    registration.onRegister = { try fixture.publishStartup(requestID: nonce) }
    try await service.ensureProbeStarted(requestID: nonce, processIsRunning: probeProducers)
    #expect(registration.unregistrations == 1)
}

@Test @MainActor func probeRebindRechecksFullIdentityAfterUnregisterBeforeRegisteringAgain() async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    let originalIdentity = try fixture.identity()
    let changedIdentity = AutomationAppIdentity(appPath: originalIdentity.appPath,
        version: originalIdentity.version, build: originalIdentity.build,
        sourceSHA256: originalIdentity.sourceSHA256, device: originalIdentity.device, inode: originalIdentity.inode,
        backend: .init(device: originalIdentity.backend.device, inode: originalIdentity.backend.inode,
            sha256: String(repeating: "b", count: 64)), agent: originalIdentity.agent,
        helperInfoSHA256: originalIdentity.helperInfoSHA256)
    var unregistered = false, fullChecks = 0, checkedPostUnregisterLease = false
    let metadata = try AutomationStartupIdentity.fingerprint(fixture.app)
    let service = try makeProbeService(fixture, registration: registration, clock: clock,
        startupInspector: {
            fullChecks += 1
            await Task.yield()
            guard unregistered else { return originalIdentity }
            // Full verification may suspend while holding only probe admission.
            // It must neither release that replay barrier nor hold operation.lock.
            let probe = open(fixture.probe.appendingPathComponent("probe.lock").path, O_RDWR | O_CLOEXEC)
            try #require(probe >= 0)
            defer { close(probe) }
            #expect(flock(probe, LOCK_EX | LOCK_NB) != 0)
            #expect(errno == EWOULDBLOCK || errno == EAGAIN)
            let operation = open(fixture.maintenance.appendingPathComponent("operation.lock").path, O_RDWR | O_CLOEXEC)
            try #require(operation >= 0)
            defer { close(operation) }
            try #require(flock(operation, LOCK_EX | LOCK_NB) == 0)
            defer { _ = flock(operation, LOCK_UN) }
            checkedPostUnregisterLease = true
            return changedIdentity
        }, startupMetadata: { try AutomationStartupIdentity.fingerprint(fixture.app) })
    let nonce = try await prepareProbe(fixture, service: service)
    let ticket = try Data(contentsOf: fixture.probe.appendingPathComponent("ticket.json"))
    registration.onUnregister = { await Task.yield(); unregistered = true }
    await #expect(throws: BackendFailure.self) {
        try await service.ensureProbeStarted(requestID: nonce, processIsRunning: probeProducers)
    }
    #expect(fullChecks == 4 && checkedPostUnregisterLease)
    #expect(registration.registrations == 1 && registration.unregistrations == 1)
    #expect(registration.status == .notRegistered)
    #expect(try AutomationStartupIdentity.fingerprint(fixture.app) == metadata)
    #expect(try Data(contentsOf: fixture.probe.appendingPathComponent("ticket.json")) == ticket)
    #expect(!FileManager.default.fileExists(atPath: fixture.probe.appendingPathComponent("consumed.json").path))
}

@Test @MainActor func authorizationOwnedCleanupNeverRemovesAnotherManagersRequest() async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    let owner = try makeProbeService(fixture, registration: registration, clock: clock)
    _ = try owner.beginAuthorization(managerPID: 12345, managerLaunchDate: Date())
    let bytes = try Data(contentsOf: fixture.probe.appendingPathComponent("authorization-ticket.json"))
    let other = try makeProbeService(fixture, registration: registration, clock: clock)
    #expect(throws: BackendFailure.self) { try other.beginAuthorization(managerPID: 9876, managerLaunchDate: Date()) }
    try await other.cleanupOwnedAuthorization()
    #expect(try Data(contentsOf: fixture.probe.appendingPathComponent("authorization-ticket.json")) == bytes)
    try await owner.cleanupOwnedAuthorization()
    #expect(!FileManager.default.fileExists(atPath: fixture.probe.path))
}

@Test @MainActor func authorizationOwnedCleanupRejectsReplacementAndProbeRequests() async throws {
    for probePrepared in [false, true] {
        let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
        let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
        let owner = try makeProbeService(fixture, registration: registration, clock: clock)
        if probePrepared { _ = try await prepareProbe(fixture, service: owner) }
        else {
            _ = try owner.beginAuthorization(managerPID: 12345, managerLaunchDate: Date())
            let path = fixture.probe.appendingPathComponent("authorization-ticket.json")
            var value = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
            value["requestID"] = UUID().uuidString
            try JSONSerialization.data(withJSONObject: value).write(to: path, options: .atomic)
        }
        await #expect(throws: BackendFailure.self) { try await owner.cleanupOwnedAuthorization() }
        #expect(registration.unregistrations == 0 && FileManager.default.fileExists(atPath: fixture.probe.path))
    }
}

@Test @MainActor func authorizationCleanupWaitsForNaturalLeaseRelease() async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    let service = try makeProbeService(fixture, registration: registration, clock: clock)
    _ = try service.beginAuthorization(managerPID: 12345, managerLaunchDate: Date())
    let descriptor = open(fixture.probe.appendingPathComponent("probe.lock").path, O_RDWR | O_CLOEXEC)
    try #require(descriptor >= 0)
    #expect(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
    await #expect(throws: BackendFailure.self) { try await service.cleanupOwnedAuthorization(timeout: .zero) }
    #expect(FileManager.default.fileExists(atPath: fixture.probe.path))
    _ = flock(descriptor, LOCK_UN); close(descriptor)
    try await service.cleanupOwnedAuthorization()
    #expect(!FileManager.default.fileExists(atPath: fixture.probe.path))
}

@Test @MainActor func authorizationOwnedCleanupRejectsReplacedLeaseWithCopiedTicket() async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    let service = try makeProbeService(fixture, registration: registration, clock: clock)
    _ = try service.beginAuthorization(managerPID: 12345, managerLaunchDate: Date())
    let ticket = try Data(contentsOf: fixture.probe.appendingPathComponent("authorization-ticket.json"))
    try FileManager.default.moveItem(at: fixture.probe, to: fixture.root.appendingPathComponent("retained-original"))
    try FileManager.default.createDirectory(at: fixture.probe, withIntermediateDirectories: false)
    try Data().write(to: fixture.probe.appendingPathComponent("probe.lock"))
    try ticket.write(to: fixture.probe.appendingPathComponent("authorization-ticket.json"))
    await #expect(throws: BackendFailure.self) { try await service.cleanupOwnedAuthorization() }
    #expect(try Data(contentsOf: fixture.probe.appendingPathComponent("authorization-ticket.json")) == ticket)
}

@Test @MainActor func authorizationOwnedCleanupCanRemoveItsEmptyPublicationLease() async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    let service = try makeProbeService(fixture, registration: registration, clock: clock)
    _ = try service.beginAuthorization(managerPID: 12345, managerLaunchDate: Date())
    try FileManager.default.removeItem(at: fixture.probe.appendingPathComponent("authorization-ticket.json"))
    try await service.cleanupOwnedAuthorization()
    #expect(!FileManager.default.fileExists(atPath: fixture.probe.path))
}

@Test @MainActor func authorizationOwnedCleanupRequiresChildExitEvenAfterDirectoryDisappears() async throws {
    let states: [Bool?] = [true, nil]
    for initialState in states {
        let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
        let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
        var processState = initialState
        let service = try makeProbeService(fixture, registration: registration, clock: clock,
            authorizationPIDRunning: { _ in processState })
        _ = try service.beginAuthorization(managerPID: 12345, managerLaunchDate: Date())
        #expect(throws: BackendFailure.self) { try service.recordAuthorizationLaunch(pid: 24680, launchDate: nil) }
        try FileManager.default.removeItem(at: fixture.probe)
        await #expect(throws: BackendFailure.self) { try await service.cleanupOwnedAuthorization() }
        #expect(registration.unregistrations == 0)
        processState = false
        try await service.cleanupOwnedAuthorization()
    }
}

@Test @MainActor func authorizationOwnedCleanupMissingDirectoryStillRequiresIdleProof() async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    var blocked = false
    let service = try makeProbeService(fixture, registration: registration, clock: clock, confirmIdle: {
        if blocked { throw AutomationInstallation.failure("Synthetic helper may still be active") }
    })
    _ = try service.beginAuthorization(managerPID: 12345, managerLaunchDate: Date())
    try FileManager.default.removeItem(at: fixture.probe)
    blocked = true
    await #expect(throws: BackendFailure.self) { try await service.cleanupOwnedAuthorization() }
    blocked = false
    try await service.cleanupOwnedAuthorization()
}

@MainActor private func authorizePrivateFix(_ fixture: ProbeRecoveryFixture,
    service: AutomationLocationProbeService, provider: ProbeRecoveryLocation,
    now: Date) async throws -> UUID {
    let nonce = try service.beginAuthorization(managerPID: 12345, managerLaunchDate: now, now: now)
    try await AutomationLocationProbeService.runAuthorizationHelper(identity: fixture.identity(), requestID: nonce,
        helper: .init(pid: 54321, launchDate: now), helperBundleIdentifier: AutomationInstallation.agentBundleID,
        directory: fixture.probe, provider: provider, activate: {}, processIsRunning: { _ in true }, now: { now })
    return nonce
}

@Test @MainActor func authorizationPrivateFixIsOwnedEphemeralAndAbsentFromDiagnostics() async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    let service = try makeProbeService(fixture, registration: registration, clock: clock)
    let now = Date(), zone = try #require(TimeZone(identifier: "Etc/UTC"))
    let expected = AutomationLocationFix(latitude: 10.123456, longitude: 20.654321, timestamp: now,
        horizontalAccuracy: 150, systemTimeZoneID: zone.identifier)
    let provider = ProbeRecoveryLocation(); provider.update = .fix(expected)
    _ = try await authorizePrivateFix(fixture, service: service, provider: provider, now: now)
    let actual = try service.readOwnedAuthorizationFix(now: now, timeZone: zone, processIsRunning: { _ in false })
    #expect(actual == expected)
    let result = try #require(try service.readAuthorizationResult())
    let diagnostic = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
    #expect(!diagnostic.contains("latitude") && !diagnostic.contains("longitude"))
    #expect(!diagnostic.contains("10.123456") && !diagnostic.contains("20.654321"))
    var info = stat()
    #expect(lstat(fixture.probe.appendingPathComponent("authorization-fix.json").path, &info) == 0)
    #expect(info.st_mode & 0o777 == 0o600)
    try await service.cleanupOwnedAuthorization()
    #expect(!FileManager.default.fileExists(atPath: fixture.probe.path))
}

@Test @MainActor func authorizationPrivateFixRejectsForeignOwnerExpiryAndTimeZoneChange() async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    let service = try makeProbeService(fixture, registration: registration, clock: clock)
    let now = Date(), zone = try #require(TimeZone(identifier: "Etc/UTC"))
    let provider = ProbeRecoveryLocation()
    provider.update = .fix(.init(latitude: 10, longitude: 20, timestamp: now,
        horizontalAccuracy: 100, systemTimeZoneID: zone.identifier))
    _ = try await authorizePrivateFix(fixture, service: service, provider: provider, now: now)
    let other = try makeProbeService(fixture, registration: registration, clock: clock)
    #expect(throws: BackendFailure.self) {
        try other.readOwnedAuthorizationFix(now: now, timeZone: zone, processIsRunning: { _ in false })
    }
    for elapsed in [301.0, 361.0] {
        #expect(throws: BackendFailure.self) {
            try service.readOwnedAuthorizationFix(now: now.addingTimeInterval(elapsed), timeZone: zone,
                processIsRunning: { _ in false })
        }
    }
    #expect(throws: BackendFailure.self) {
        try service.readOwnedAuthorizationFix(now: now, timeZone: TimeZone(identifier: "America/Los_Angeles")!,
            processIsRunning: { _ in false })
    }
    #expect(throws: BackendFailure.self) {
        try service.readOwnedAuthorizationFix(now: now, timeZone: zone, processIsRunning: { _ in nil })
    }
    try await service.cleanupOwnedAuthorization()
}

@Test @MainActor func authorizationPrivateFixRejectsAlteredBindingsAndInvalidPayload() async throws {
    let mutations: [(inout [String: Any]) -> Void] = [
        { $0["version"] = 3 },
        { $0["requestID"] = UUID().uuidString },
        { $0["ownerUID"] = getuid() + 1 },
        { value in var item = value["installation"] as! [String: Any]; item["sourceSHA256"] = "different"; value["installation"] = item },
        { value in var item = value["helper"] as! [String: Any]; item["pid"] = 54322; value["helper"] = item },
        { $0["helperBundleIdentifier"] = "another.helper" },
        { $0["completedAt"] = ($0["completedAt"] as! Double) + 1 },
        { value in var item = value["fix"] as! [String: Any]; item["latitude"] = 999; value["fix"] = item },
        { value in var item = value["fix"] as! [String: Any]; item["timestamp"] = (item["timestamp"] as! Double) - 1; value["fix"] = item }
    ]
    for mutation in mutations {
        let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
        let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
        let service = try makeProbeService(fixture, registration: registration, clock: clock)
        let now = Date(), zone = try #require(TimeZone(identifier: "Etc/UTC"))
        let provider = ProbeRecoveryLocation()
        provider.update = .fix(.init(latitude: 10, longitude: 20, timestamp: now,
            horizontalAccuracy: 100, systemTimeZoneID: zone.identifier))
        _ = try await authorizePrivateFix(fixture, service: service, provider: provider, now: now)
        let path = fixture.probe.appendingPathComponent("authorization-fix.json")
        var value = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        mutation(&value)
        try JSONSerialization.data(withJSONObject: value).write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        #expect(throws: BackendFailure.self) {
            try service.readOwnedAuthorizationFix(now: now, timeZone: zone, processIsRunning: { _ in false })
        }
    }
}

@Test @MainActor func authorizationPrivateFixIsNotPublishedAfterCancellationOrDenial() async throws {
    for cancelled in [false, true] {
        let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
        let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
        let service = try makeProbeService(fixture, registration: registration, clock: clock)
        let now = Date(), zone = try #require(TimeZone(identifier: "Etc/UTC"))
        let provider = ProbeRecoveryLocation()
        provider.authorization = cancelled ? .authorized : .denied
        provider.update = .fix(.init(latitude: 10, longitude: 20, timestamp: now,
            horizontalAccuracy: 100, systemTimeZoneID: zone.identifier))
        let nonce = try service.beginAuthorization(managerPID: 12345, managerLaunchDate: now, now: now)
        if cancelled {
            provider.onRequest = {
                do { try service.cancelAuthorization(requestID: nonce) }
                catch { Issue.record(error) }
            }
        }
        try await AutomationLocationProbeService.runAuthorizationHelper(identity: fixture.identity(), requestID: nonce,
            helper: .init(pid: 54321, launchDate: now), helperBundleIdentifier: AutomationInstallation.agentBundleID,
            directory: fixture.probe, provider: provider, activate: {}, processIsRunning: { _ in true }, now: { now })
        #expect(!FileManager.default.fileExists(atPath: fixture.probe.appendingPathComponent("authorization-fix.json").path))
        #expect(try service.readAuthorizationResult()?.usableFix == false)
        #expect(try service.readOwnedAuthorizationFix(now: now, timeZone: zone, processIsRunning: { _ in false }) == nil)
        try await service.cleanupOwnedAuthorization()
    }
}

@Test @MainActor func authorizationPrivateFixIsUnavailableAfterLateCancellation() async throws {
    let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
    let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
    let service = try makeProbeService(fixture, registration: registration, clock: clock)
    let now = Date(), zone = try #require(TimeZone(identifier: "Etc/UTC"))
    let provider = ProbeRecoveryLocation()
    provider.update = .fix(.init(latitude: 10, longitude: 20, timestamp: now,
        horizontalAccuracy: 100, systemTimeZoneID: zone.identifier))
    let nonce = try await authorizePrivateFix(fixture, service: service, provider: provider, now: now)
    try service.cancelAuthorization(requestID: nonce)
    #expect(try service.readOwnedAuthorizationFix(now: now, timeZone: zone, processIsRunning: { _ in false }) == nil)
    try await service.cleanupOwnedAuthorization()
    #expect(!FileManager.default.fileExists(atPath: fixture.probe.path))
}

@Test @MainActor func authorizationPrivateFixRejectsReplacedSessionOrUnsafePermissions() async throws {
    for replaced in [false, true] {
        let fixture = try ProbeRecoveryFixture(); defer { fixture.dispose() }
        let registration = ProbeRecoveryRegistration(), clock = ProbeRecoveryClock()
        let service = try makeProbeService(fixture, registration: registration, clock: clock)
        let now = Date(), zone = try #require(TimeZone(identifier: "Etc/UTC"))
        let provider = ProbeRecoveryLocation()
        provider.update = .fix(.init(latitude: 10, longitude: 20, timestamp: now,
            horizontalAccuracy: 100, systemTimeZoneID: zone.identifier))
        _ = try await authorizePrivateFix(fixture, service: service, provider: provider, now: now)
        if replaced {
            let retained = fixture.root.appendingPathComponent("retained-original")
            try FileManager.default.moveItem(at: fixture.probe, to: retained)
            try FileManager.default.copyItem(at: retained, to: fixture.probe)
        } else {
            try FileManager.default.setAttributes([.posixPermissions: 0o644],
                ofItemAtPath: fixture.probe.appendingPathComponent("authorization-fix.json").path)
        }
        #expect(throws: BackendFailure.self) {
            try service.readOwnedAuthorizationFix(now: now, timeZone: zone, processIsRunning: { _ in false })
        }
    }
}
