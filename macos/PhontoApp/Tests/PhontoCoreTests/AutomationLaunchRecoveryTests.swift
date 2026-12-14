import Darwin
import Foundation
import Testing
@testable import PhontoCore

@MainActor private final class LaunchClock {
    var elapsed: Duration = .zero
    var step: (() throws -> Void)?
    func sleep(_ duration: Duration) async throws {
        elapsed += duration
        try step?()
        await Task.yield()
    }
    var runner: AutomationLaunchRecovery {
        AutomationLaunchRecovery(policy: .init(initialWait: .milliseconds(20), repairWait: .milliseconds(30),
            reboundWait: .milliseconds(20), pollInterval: .milliseconds(10)),
            now: { self.elapsed }, sleep: { try await self.sleep($0) })
    }
}

@MainActor private final class LaunchRegistration: AutomationServiceRegistration {
    var status: AutomationServiceStatus = .notRegistered
    var registrations = 0
    var removals = 0
    var onRegister: (() throws -> Void)?
    var onUnregister: (() throws -> Void)?
    func register() throws { registrations += 1; status = .enabled; try onRegister?() }
    func unregister() async throws { try onUnregister?(); removals += 1; status = .notRegistered }
}

@MainActor private final class LaunchClient: AutomationLaunchClient {
    var isRunning = false
    var terminationStatus: Int32 = 0
    var arguments: [String] = []
    var terminations = 0
    var exitsOnTermination = true
    var onTermination: (() -> Void)?
    func start(arguments: [String]) throws { self.arguments = arguments; isRunning = true }
    func requestTermination() {
        terminations += 1
        if exitsOnTermination { isRunning = false }
        onTermination?()
    }
}

@MainActor private struct LaunchFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("phonto-startup-\(UUID().uuidString)")
    var state: URL { root.appendingPathComponent("state/automation") }
    var storage: AutomationStore { AutomationStore(directory: state) }
    var control: AutomationControl { AutomationControl(rootURL: state) }
    var identity: AutomationAppIdentity {
        AutomationAppIdentity(appPath: root.appendingPathComponent("Phonto.app").path, version: "0.12.2", build: "39",
            sourceSHA256: String(repeating: "a", count: 64), device: 1, inode: 2,
            backend: .init(device: 1, inode: 3, sha256: String(repeating: "b", count: 64)),
            agent: .init(device: 1, inode: 4, sha256: String(repeating: "c", count: 64)),
            helperInfoSHA256: String(repeating: "d", count: 64))
    }
    init() throws { _ = try storage.saveRules(.init(globalEnabled: true, presets: []), expectedRevision: nil) }
    func dispose() { try? FileManager.default.removeItem(at: root) }
    func process(pid: Int32 = 1234567, start: UInt64 = 10) -> AutomationProcessIdentity {
        .init(pid: pid, userID: getuid(), startSeconds: start, startMicroseconds: 1,
              executablePath: URL(fileURLWithPath: identity.appPath).appendingPathComponent(AutomationInstallation.agentPath).path)
    }
    func session(process: AutomationProcessIdentity?, instanceID: UUID = UUID()) -> AutomationAgentSession {
        .init(version: 1, instanceID: instanceID, pid: process?.pid ?? 1234567, installation: identity, process: process)
    }
}

@Test @MainActor func launchRecoveryHealthyEntryDoesNotRequestRecovery() async throws {
    let clock = LaunchClock()
    var phases: [AutomationLaunchPhase] = []
    try await clock.runner.ensureStarted(status: { .enabled }, validate: {}, isReady: { true },
        requestStart: { Issue.record("Healthy entry must not request another start") },
        rebind: { Issue.record("Healthy entry must not unregister") }, phaseChanged: { phases.append($0) })
    #expect(phases == [.starting, .running] && clock.elapsed == .zero)
}

@Test @MainActor func launchRecoveryClientTimeoutIsBoundedAndNeverUsesKillFlag() async {
    let client = LaunchClient(), clock = LaunchClock()
    await #expect(throws: AutomationLaunchRequestFailure.self) {
        try await AutomationLaunchRecovery.requestStart(serviceLabel: AutomationInstallation.serviceLabel,
            client: client, timeout: .milliseconds(20), terminationGrace: .milliseconds(10),
            now: { clock.elapsed }, sleep: { try await clock.sleep($0) })
    }
    #expect(client.terminations == 1 && clock.elapsed == .milliseconds(20))
    #expect(client.arguments == ["kickstart", "gui/\(getuid())/\(AutomationInstallation.serviceLabel)"])
    #expect(!client.arguments.contains("-k"))
}

@Test @MainActor func launchRecoveryUnresponsiveStartClientRemainsAnUncertainFailure() async {
    let client = LaunchClient(), clock = LaunchClock()
    client.exitsOnTermination = false
    await #expect(throws: BackendFailure.self) {
        try await AutomationLaunchRecovery.requestStart(serviceLabel: AutomationLocationProbeService.serviceLabel,
            client: client, timeout: .milliseconds(20), terminationGrace: .milliseconds(10),
            now: { clock.elapsed }, sleep: { try await clock.sleep($0) })
    }
    #expect(client.terminations == 1 && client.isRunning && clock.elapsed == .milliseconds(30))
}

@Test @MainActor func launchRecoveryCancelledStartClientReturnsNaturallyBeforeCancellation() async throws {
    let client = LaunchClient(), clock = LaunchClock()
    var task: Task<Void, Error>?
    clock.step = { task?.cancel(); client.isRunning = false }
    task = Task {
        try await AutomationLaunchRecovery.requestStart(serviceLabel: AutomationInstallation.serviceLabel,
            client: client, timeout: .milliseconds(20), now: { clock.elapsed }, sleep: { try await clock.sleep($0) })
    }
    await #expect(throws: CancellationError.self) { try await task!.value }
    #expect(client.terminations == 0 && !client.isRunning)
}

@Test @MainActor func launchRecoveryStartClientRejectsUnrelatedJobs() async {
    let client = LaunchClient()
    await #expect(throws: BackendFailure.self) {
        try await AutomationLaunchRecovery.requestStart(serviceLabel: "unrelated.service", client: client)
    }
    #expect(client.arguments.isEmpty && client.terminations == 0)
}

@Test @MainActor func launchRecoveryRequestsOneStartAndOneRebindBeforeRealSuccess() async throws {
    let clock = LaunchClock()
    var starts = 0, rebinds = 0, ready = false
    var phases: [AutomationLaunchPhase] = []
    try await clock.runner.ensureStarted(status: { .enabled }, validate: {}, isReady: { ready },
        requestStart: { starts += 1 }, rebind: { rebinds += 1; ready = true },
        phaseChanged: { phases.append($0) })
    #expect(starts == 1 && rebinds == 1 && phases == [.starting, .recovering, .running])
    #expect(clock.elapsed == .milliseconds(50))
}

@Test @MainActor func launchRecoveryBoundedFailureNeverTreatsRegistrationAsRunning() async {
    let clock = LaunchClock()
    var starts = 0, rebinds = 0
    var phases: [AutomationLaunchPhase] = []
    await #expect(throws: BackendFailure.self) {
        try await clock.runner.ensureStarted(status: { .enabled }, validate: {}, isReady: { false },
            requestStart: { starts += 1 }, rebind: { rebinds += 1 }, phaseChanged: { phases.append($0) })
    }
    #expect(starts == 1 && rebinds == 1 && clock.elapsed == .milliseconds(70))
    #expect(phases.last == .failed && !phases.contains(.running))
}

@Test @MainActor func launchRecoveryDoesNotStartWhenPermissionOrStateIsUnknown() async {
    for status in [AutomationServiceStatus.requiresApproval, .unknown, .notRegistered, .notFound] {
        await #expect(throws: BackendFailure.self) {
            try await LaunchClock().runner.ensureStarted(status: { status }, validate: {}, isReady: { true },
                requestStart: { Issue.record("An ineligible registration must not be started") },
                rebind: { Issue.record("An ineligible registration must not be rebound") })
        }
    }
}

@Test @MainActor func launchRecoveryRechecksIntentBeforeAcceptingEntry() async {
    var valid = true
    var phases: [AutomationLaunchPhase] = []
    await #expect(throws: BackendFailure.self) {
        try await LaunchClock().runner.ensureStarted(status: { .enabled }, validate: {
            if !valid { throw AutomationInstallation.failure("Changed intent") }
        }, isReady: { valid = false; return true }, requestStart: {}, rebind: {}, phaseChanged: { phases.append($0) })
    }
    #expect(!phases.contains(.running) && phases.last == .failed)
}

@Test @MainActor func launchRecoveryStartErrorNeedsActualEntryToBecomeSuccess() async throws {
    let clock = LaunchClock()
    var ready = false
    try await clock.runner.ensureStarted(status: { .enabled }, validate: {}, isReady: { ready }, requestStart: {
        ready = true
        throw AutomationLaunchRequestFailure.exitedUnsuccessfully(status: 78)
    }, rebind: { Issue.record("Already running helper must not be rebound") })
    await #expect(throws: BackendFailure.self) {
        try await LaunchClock().runner.ensureStarted(status: { .enabled }, validate: {}, isReady: { false }, requestStart: {
            throw AutomationInstallation.failure("Start request failed")
        }, rebind: { Issue.record("An unexplained start error must not be hidden by another registration") })
    }
}

@Test @MainActor func launchRecoveryTerminalStartFailureStillAllowsOneGuardedRebind() async throws {
    for timeout in [false, true] {
        let clock = LaunchClock()
        var ready = false, starts = 0, rebinds = 0
        try await clock.runner.ensureStarted(status: { .enabled }, validate: {}, isReady: { ready }, requestStart: {
            starts += 1
            if timeout { throw AutomationLaunchRequestFailure.timedOutAfterExit(status: 15) }
            throw AutomationLaunchRequestFailure.exitedUnsuccessfully(status: 78)
        }, rebind: { rebinds += 1; ready = true })
        #expect(starts == 1 && rebinds == 1 && clock.elapsed == .milliseconds(50))
    }
}

@Test @MainActor func launchRecoveryTerminalFailureExhaustionRetainsTheClientDiagnostic() async {
    let clock = LaunchClock()
    var starts = 0, rebinds = 0
    do {
        try await clock.runner.ensureStarted(status: { .enabled }, validate: {}, isReady: { false }, requestStart: {
            starts += 1
            throw AutomationLaunchRequestFailure.exitedUnsuccessfully(status: 78)
        }, rebind: { rebinds += 1 })
        Issue.record("Missing helper entry must remain a failure")
    } catch {
        #expect(error.localizedDescription.contains("status 78"))
        #expect(error.localizedDescription.contains("did not confirm startup"))
    }
    #expect(starts == 1 && rebinds == 1 && clock.elapsed == .milliseconds(70))
}

@Test @MainActor func launchRecoveryGenericStartFailureCannotBeSupersededByLateReadiness() async {
    var ready = false, rebinds = 0
    var phases: [AutomationLaunchPhase] = []
    await #expect(throws: BackendFailure.self) {
        try await LaunchClock().runner.ensureStarted(status: { .enabled }, validate: {}, isReady: { ready }, requestStart: {
            ready = true
            throw AutomationInstallation.failure("The client could not be spawned or inspected")
        }, rebind: { rebinds += 1 }, phaseChanged: { phases.append($0) })
    }
    #expect(ready && rebinds == 0 && !phases.contains(.running))
}

@Test @MainActor func launchRecoveryLiveStartClientBlocksRebindEvenWithLateEntry() async {
    let client = LaunchClient(), clock = LaunchClock()
    client.exitsOnTermination = false
    var rebinds = 0
    var phases: [AutomationLaunchPhase] = []
    await #expect(throws: BackendFailure.self) {
        try await clock.runner.ensureStarted(status: { .enabled }, validate: {},
            isReady: { !client.arguments.isEmpty }, requestStart: {
                try await AutomationLaunchRecovery.requestStart(serviceLabel: AutomationInstallation.serviceLabel,
                    client: client, timeout: .milliseconds(20), terminationGrace: .milliseconds(10),
                    now: { clock.elapsed }, sleep: { try await clock.sleep($0) })
            }, rebind: { rebinds += 1 }, phaseChanged: { phases.append($0) })
    }
    #expect(client.isRunning && client.terminations == 1 && rebinds == 0)
    #expect(!phases.contains(.running))
}

@Test @MainActor func launchRecoveryCancellationAfterTimedOutClientExitStaysCancellation() async throws {
    let client = LaunchClient(), clock = LaunchClock()
    var task: Task<Void, Error>?
    var rebinds = 0
    client.onTermination = { task?.cancel() }
    task = Task {
        try await clock.runner.ensureStarted(status: { .enabled }, validate: {}, isReady: { false }, requestStart: {
            try await AutomationLaunchRecovery.requestStart(serviceLabel: AutomationInstallation.serviceLabel,
                client: client, timeout: .milliseconds(20), terminationGrace: .milliseconds(10),
                now: { clock.elapsed }, sleep: { try await clock.sleep($0) })
        }, rebind: { rebinds += 1 })
    }
    await #expect(throws: CancellationError.self) { try await task!.value }
    #expect(!client.isRunning && client.terminations == 1 && rebinds == 0)
}

@Test @MainActor func launchRecoveryCancellationDuringTerminalFailureWaitDoesNotRebind() async throws {
    let clock = LaunchClock()
    var task: Task<Void, Error>?
    var requested = false, rebinds = 0
    clock.step = { if requested { task?.cancel() } }
    task = Task {
        try await clock.runner.ensureStarted(status: { .enabled }, validate: {}, isReady: { false }, requestStart: {
            requested = true
            throw AutomationLaunchRequestFailure.exitedUnsuccessfully(status: 78)
        }, rebind: { rebinds += 1 })
    }
    await #expect(throws: CancellationError.self) { try await task!.value }
    #expect(requested && rebinds == 0)
}

@Test @MainActor func launchRecoveryTerminalFailurePreservesConcurrentStopAndConfiguration() async throws {
    for changeConfiguration in [false, true] {
        let fixture = try LaunchFixture(); defer { fixture.dispose() }
        let registration = LaunchRegistration(), clock = LaunchClock()
        var externalStop: AutomationStopRequest?
        let service = AutomationService(rootURL: fixture.state, registration: registration,
            inspectIdentity: { fixture.identity }, confirmNoWriters: {}, confirmNoLocationSetup: {}, recovery: clock.runner,
            requestStart: {
                if changeConfiguration {
                    var rules = try #require(try fixture.storage.loadRules())
                    rules.globalEnabled = false
                    _ = try fixture.storage.saveRules(rules, expectedRevision: rules.revision)
                } else {
                    externalStop = try fixture.control.requestStop()
                }
                throw AutomationLaunchRequestFailure.exitedUnsuccessfully(status: 78)
            })
        await #expect(throws: (any Error).self) { try await service.enable() }
        #expect(registration.registrations == 1 && registration.removals == 1)
        if changeConfiguration {
            #expect(try fixture.storage.loadRules()?.globalEnabled == false)
        } else {
            #expect(try fixture.control.stopRequest() == externalStop && externalStop != nil)
        }
    }
}

@Test @MainActor func launchRecoveryAcceptsOnlyFreshMatchingSessionAndProcess() throws {
    let fixture = try LaunchFixture(); defer { fixture.dispose() }
    let process = fixture.process()
    let session = fixture.session(process: process)
    try fixture.control.publishSession(session)
    #expect(try fixture.control.verifiedRunningSession(expectedInstallation: fixture.identity,
        inspectProcess: { _ in process }) == session)
    #expect(try fixture.control.verifiedRunningSession(expectedInstallation: fixture.identity,
        excludingInstanceID: session.instanceID, inspectProcess: { _ in process }) == nil)
    #expect(try fixture.control.verifiedRunningSession(expectedInstallation: fixture.identity,
        inspectProcess: { _ in fixture.process(start: 11) }) == nil)
    #expect(try fixture.control.verifiedRunningSession(expectedInstallation: fixture.identity,
        inspectProcess: { _ in nil }) == nil)
    try fixture.control.publishSession(fixture.session(process: nil))
    #expect(try fixture.control.verifiedRunningSession(expectedInstallation: fixture.identity,
        inspectProcess: { _ in process }) == nil)
}

@Test @MainActor func launchRecoveryRejectsChangedSessionWhileInspectingItsProcess() throws {
    let fixture = try LaunchFixture(); defer { fixture.dispose() }
    let process = fixture.process()
    try fixture.control.publishSession(fixture.session(process: process))
    #expect(try fixture.control.verifiedRunningSession(expectedInstallation: fixture.identity, inspectProcess: { _ in
        try fixture.control.publishSession(fixture.session(process: process))
        return process
    }) == nil)
}

@Test @MainActor func launchRecoveryDecodesLegacySessionWithoutInventingProcessEvidence() throws {
    let fixture = try LaunchFixture(); defer { fixture.dispose() }
    let legacy = fixture.session(process: nil)
    let data = try JSONEncoder().encode(legacy)
    #expect(!String(decoding: data, as: UTF8.self).contains("\"process\""))
    #expect(try JSONDecoder().decode(AutomationAgentSession.self, from: data).process == nil)
}

@Test @MainActor func launchRecoveryServiceWaitsForMatchingSessionWithoutChangingRulesOrRuntime() async throws {
    let fixture = try LaunchFixture(); defer { fixture.dispose() }
    let before = try Data(contentsOf: fixture.state.appendingPathComponent("rules.json"))
    let registration = LaunchRegistration(), process = fixture.process()
    registration.onRegister = { try fixture.control.publishSession(fixture.session(process: process)) }
    let service = AutomationService(rootURL: fixture.state, appURL: URL(fileURLWithPath: fixture.identity.appPath),
        registration: registration, inspectIdentity: { fixture.identity }, confirmNoWriters: {},
        confirmNoLocationSetup: {}, recovery: LaunchClock().runner,
        requestStart: { Issue.record("Healthy helper must not be restarted") }, inspectProcess: { _ in process })
    try await service.enable()
    #expect(service.launchPhase == .running && registration.registrations == 1 && registration.removals == 0)
    #expect(try Data(contentsOf: fixture.state.appendingPathComponent("rules.json")) == before)
    #expect(!FileManager.default.fileExists(atPath: fixture.state.appendingPathComponent("runtime.json").path))
}

@Test @MainActor func launchRecoveryServicePreservesApprovalBehindStopBarrier() async throws {
    let fixture = try LaunchFixture(); defer { fixture.dispose() }
    let registration = LaunchRegistration()
    registration.onRegister = { registration.status = .requiresApproval }
    let service = AutomationService(rootURL: fixture.state, registration: registration,
        inspectIdentity: { fixture.identity }, confirmNoWriters: {}, confirmNoLocationSetup: {},
        recovery: LaunchClock().runner, requestStart: { Issue.record("Approval must not be bypassed") })
    await #expect(throws: BackendFailure.self) { try await service.enable() }
    #expect(registration.status == .requiresApproval && registration.removals == 0)
    #expect(try fixture.control.stopRequest() != nil && service.launchPhase == .failed)
}

@Test @MainActor func launchRecoveryServiceBlocksLocationSetupBeforeRegistration() async throws {
    let fixture = try LaunchFixture(); defer { fixture.dispose() }
    let registration = LaunchRegistration()
    let service = AutomationService(rootURL: fixture.state, registration: registration,
        inspectIdentity: { fixture.identity }, confirmNoWriters: {},
        confirmNoLocationSetup: { throw AutomationInstallation.failure("Authorization prompt active") })
    await #expect(throws: BackendFailure.self) { try await service.enable() }
    #expect(registration.registrations == 0 && registration.removals == 0)
}

@Test @MainActor func launchRecoveryServiceStopsAfterConfigurationChangesDuringWait() async throws {
    let fixture = try LaunchFixture(); defer { fixture.dispose() }
    let registration = LaunchRegistration(), clock = LaunchClock()
    var changed = false
    clock.step = {
        if !changed {
            var document = try #require(try fixture.storage.loadRules())
            document.globalEnabled = false
            _ = try fixture.storage.saveRules(document, expectedRevision: document.revision)
            changed = true
        }
    }
    let service = AutomationService(rootURL: fixture.state, registration: registration,
        inspectIdentity: { fixture.identity }, confirmNoWriters: {}, confirmNoLocationSetup: {}, recovery: clock.runner,
        requestStart: { Issue.record("Changed intent must stop recovery") })
    await #expect(throws: AutomationStoreError.self) { try await service.enable() }
    #expect(registration.registrations == 1 && registration.removals == 1)
    #expect(try fixture.control.stopRequest() != nil)
    #expect(try fixture.storage.loadRules()?.globalEnabled == false)
}

@Test @MainActor func launchRecoveryServiceDoesNotClearAnotherStopIntent() async throws {
    let fixture = try LaunchFixture(); defer { fixture.dispose() }
    let registration = LaunchRegistration(), clock = LaunchClock()
    var external: AutomationStopRequest?
    clock.step = { if external == nil { external = try fixture.control.requestStop() } }
    let service = AutomationService(rootURL: fixture.state, registration: registration,
        inspectIdentity: { fixture.identity }, confirmNoWriters: {}, confirmNoLocationSetup: {}, recovery: clock.runner,
        requestStart: { Issue.record("Another controller's stop must win") })
    await #expect(throws: BackendFailure.self) { try await service.enable() }
    #expect(try fixture.control.stopRequest() == external && external != nil)
    #expect(registration.registrations == 1 && registration.removals == 1)
}

@Test @MainActor func launchRecoveryServiceRejectsReplacementBeforeStartRequest() async throws {
    let fixture = try LaunchFixture(); defer { fixture.dispose() }
    let registration = LaunchRegistration(), clock = LaunchClock()
    var replaced = false
    clock.step = { replaced = true }
    let service = AutomationService(rootURL: fixture.state, registration: registration, inspectIdentity: {
        if replaced { throw AutomationInstallation.failure("Replaced installation") }
        return fixture.identity
    }, confirmNoWriters: {}, confirmNoLocationSetup: {}, recovery: clock.runner,
        requestStart: { Issue.record("Replacement must stop startup recovery") })
    await #expect(throws: BackendFailure.self) { try await service.enable() }
    #expect(registration.registrations == 1 && registration.removals == 1)
}

@Test @MainActor func launchRecoveryCancellationDrainsWithoutFurtherRecovery() async throws {
    let fixture = try LaunchFixture(); defer { fixture.dispose() }
    let registration = LaunchRegistration(), clock = LaunchClock()
    var task: Task<Void, Error>?
    clock.step = { task?.cancel() }
    let service = AutomationService(rootURL: fixture.state, registration: registration,
        inspectIdentity: { fixture.identity }, confirmNoWriters: {}, confirmNoLocationSetup: {}, recovery: clock.runner,
        requestStart: { Issue.record("Cancellation must not request recovery") })
    task = Task { try await service.enable() }
    await #expect(throws: CancellationError.self) { try await task!.value }
    #expect(registration.registrations == 1 && registration.removals == 1)
    #expect(try fixture.control.stopRequest() != nil && service.launchPhase == .failed)
}

@Test @MainActor func launchRecoveryRebindWaitsForWriterAcknowledgment() async throws {
    let fixture = try LaunchFixture(); defer { fixture.dispose() }
    let registration = LaunchRegistration(), clock = LaunchClock()
    var ready = false, writerFinished = false
    var acknowledge: Task<Void, Error>?
    registration.onRegister = { if registration.registrations == 2 { ready = true } }
    registration.onUnregister = { #expect(writerFinished) }
    let service = AutomationService(rootURL: fixture.state, registration: registration,
        inspectIdentity: { fixture.identity }, confirmNoWriters: {}, confirmNoLocationSetup: {}, recovery: clock.runner,
        requestStart: {
            let session = try fixture.control.publishSession(identity: fixture.identity)
            acknowledge = Task { @MainActor in
                while try fixture.control.stopRequest() == nil { await Task.yield() }
                let stop = try #require(try fixture.control.stopRequest())
                writerFinished = true
                try fixture.control.acknowledgeStop(stop, session: session)
            }
        }, inspectProcess: { _ in nil }, isReady: { _, _ in ready })
    try await service.enable()
    try await acknowledge?.value
    #expect(writerFinished && registration.registrations == 2 && registration.removals == 1)
    let remainingStop = try fixture.control.stopRequest()
    #expect(service.launchPhase == .running && remainingStop == nil)
}

@Test @MainActor func launchRecoveryRulesLeaseExcludesConcurrentSaveAndStop() throws {
    let fixture = try LaunchFixture(); defer { fixture.dispose() }
    let expected = try fixture.storage.loadRules()
    try fixture.storage.withRulesSnapshot(expected: expected) {
        #expect(throws: AutomationStoreError.self) { try fixture.control.requestStop() }
        #expect(throws: AutomationStoreError.self) {
            _ = try fixture.storage.saveRules(expected!, expectedRevision: expected!.revision)
        }
    }
    let stop = try fixture.control.requestStop()
    #expect(try fixture.control.stopRequest() == stop)
}

@Test @MainActor func launchRecoveryStopWaitsForTransientRulesLeaseThenUnregisters() async throws {
    let fixture = try LaunchFixture(); defer { fixture.dispose() }
    let descriptor = open(fixture.state.appendingPathComponent("rules.lock").path, O_RDWR | O_CLOEXEC)
    try #require(descriptor >= 0)
    defer { close(descriptor) }
    try #require(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
    let registration = LaunchRegistration(); registration.status = .enabled
    let service = AutomationService(rootURL: fixture.state, registration: registration,
        inspectIdentity: { fixture.identity }, confirmNoWriters: {}, confirmNoLocationSetup: {})
    let release = Task { @MainActor in
        try await Task.sleep(for: .milliseconds(20))
        #expect(try fixture.control.stopRequest() == nil)
        _ = flock(descriptor, LOCK_UN)
    }
    try await service.stopAndUnregister(timeout: .seconds(1))
    try await release.value
    let stop = try fixture.control.stopRequest()
    #expect(registration.removals == 1 && stop != nil)
}

@Test @MainActor func launchRecoveryStopTimeoutPreservesRegistrationAndHeldRulesLease() async throws {
    let fixture = try LaunchFixture(); defer { fixture.dispose() }
    let descriptor = open(fixture.state.appendingPathComponent("rules.lock").path, O_RDWR | O_CLOEXEC)
    try #require(descriptor >= 0)
    defer { _ = flock(descriptor, LOCK_UN); close(descriptor) }
    try #require(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
    let registration = LaunchRegistration(); registration.status = .enabled
    let service = AutomationService(rootURL: fixture.state, registration: registration,
        inspectIdentity: { fixture.identity }, confirmNoWriters: {}, confirmNoLocationSetup: {})
    await #expect(throws: BackendFailure.self) { try await service.stopAndUnregister(timeout: .zero) }
    #expect(registration.removals == 0 && registration.status == .enabled)
    #expect(try fixture.control.stopRequest() == nil)
}

@Test @MainActor func launchRecoveryManualLeaseReleaseDoesNotWaitForInheritedDescriptor() throws {
    let fixture = try LaunchFixture(); defer { fixture.dispose() }
    let path = fixture.state.appendingPathComponent("manual.lock").path
    let owner = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    try #require(owner >= 0)
    try #require(flock(owner, LOCK_EX | LOCK_NB) == 0)
    let inherited = dup(owner)
    try #require(inherited >= 0)
    defer { close(inherited) }
    releaseAutomationManualLease(owner)
    let next = open(path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
    try #require(next >= 0)
    defer { _ = flock(next, LOCK_UN); close(next) }
    #expect(flock(next, LOCK_EX | LOCK_NB) == 0)
}

@Test @MainActor func launchRecoveryStopReturnsItsExactIssuedAuthority() async throws {
    let fixture = try LaunchFixture(); defer { fixture.dispose() }
    let registration = LaunchRegistration(); registration.status = .enabled
    var issued: AutomationStopRequest?
    registration.onUnregister = { issued = try fixture.control.stopRequest() }
    let service = AutomationService(rootURL: fixture.state, registration: registration,
        inspectIdentity: { fixture.identity }, confirmNoWriters: {}, confirmNoLocationSetup: {})
    let result = try await service.stopAndUnregister()
    #expect(result != nil && result == issued)
    #expect(try fixture.control.stopRequest() == result)
}

@Test @MainActor func launchRecoveryStopRejectsForeignAuthorityPublishedDuringUnregister() async throws {
    let fixture = try LaunchFixture(); defer { fixture.dispose() }
    let registration = LaunchRegistration(); registration.status = .enabled
    var issued: AutomationStopRequest?, replacement: AutomationStopRequest?
    registration.onUnregister = {
        issued = try fixture.control.stopRequest()
        replacement = try fixture.control.requestStop()
    }
    let service = AutomationService(rootURL: fixture.state, registration: registration,
        inspectIdentity: { fixture.identity }, confirmNoWriters: {}, confirmNoLocationSetup: {})
    await #expect(throws: BackendFailure.self) { try await service.stopAndUnregister() }
    #expect(issued != nil && replacement != nil && issued != replacement)
    #expect(try fixture.control.stopRequest() == replacement)
    #expect(registration.removals == 1 && registration.status == .notRegistered)
    #expect(!FileManager.default.fileExists(atPath: fixture.state.appendingPathComponent("service-state.json").path))
}

@Test @MainActor func launchRecoveryFullStartupChecksAreNotRepeatedByPolls() async throws {
    let fixture = try LaunchFixture(); defer { fixture.dispose() }
    let registration = LaunchRegistration(), clock = LaunchClock()
    var fullChecks = 0, metadataChecks = 0, readyChecks = 0
    let service = AutomationService(rootURL: fixture.state, registration: registration,
        inspectStartupIdentity: {
            fullChecks += 1
            await Task.yield()
            return fixture.identity
        }, inspectStartupMetadata: { metadataChecks += 1; return Data([1]) },
        confirmNoWriters: {}, confirmNoLocationSetup: {}, recovery: clock.runner,
        isReady: { _, _ in readyChecks += 1; return readyChecks >= 2 })
    try await service.enable()
    #expect(fullChecks == 2 && metadataChecks > fullChecks && readyChecks >= 3)
    #expect(registration.registrations == 1 && registration.removals == 0 && service.launchPhase == .running)
}

@Test @MainActor func launchRecoveryInitialAsyncInspectionRechecksRulesStopCancellationAndSupersession() async throws {
    for mutation in ["rules", "stop", "cancel", "supersede"] {
        let fixture = try LaunchFixture(); defer { fixture.dispose() }
        let registration = LaunchRegistration()
        var release: CheckedContinuation<Void, Never>?
        let service = AutomationService(rootURL: fixture.state, registration: registration,
            inspectStartupIdentity: {
                await withCheckedContinuation { release = $0 }
                return fixture.identity
            }, inspectStartupMetadata: { Data([1]) }, confirmNoWriters: {}, confirmNoLocationSetup: {},
            isReady: { _, _ in true })
        let operation = Task { try await service.enable() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while release == nil, ContinuousClock.now < deadline { await Task.yield() }
        let continuation = try #require(release)
        var expectedStop: AutomationStopRequest?
        switch mutation {
        case "rules":
            var rules = try #require(try fixture.storage.loadRules())
            rules.globalEnabled = false
            _ = try fixture.storage.saveRules(rules, expectedRevision: rules.revision)
        case "stop": expectedStop = try fixture.control.requestStop()
        case "cancel": operation.cancel()
        default: expectedStop = try await service.stopAndUnregister(timeout: .milliseconds(10))
        }
        continuation.resume()
        do { try await operation.value; Issue.record("Stale startup was accepted: \(mutation)") } catch {}
        #expect(registration.registrations == 0)
        if let expectedStop { #expect(try fixture.control.stopRequest() == expectedStop) }
    }
}

@Test @MainActor func launchRecoveryFinalAsyncInspectionCannotOverwriteNewerStop() async throws {
    let fixture = try LaunchFixture(); defer { fixture.dispose() }
    let registration = LaunchRegistration()
    var fullChecks = 0
    var release: CheckedContinuation<Void, Never>?
    let service = AutomationService(rootURL: fixture.state, registration: registration,
        inspectStartupIdentity: {
            fullChecks += 1
            if fullChecks == 2 { await withCheckedContinuation { release = $0 } }
            return fixture.identity
        }, inspectStartupMetadata: { Data([1]) }, confirmNoWriters: {}, confirmNoLocationSetup: {},
        isReady: { _, _ in true })
    let operation = Task { try await service.enable() }
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while release == nil, ContinuousClock.now < deadline { await Task.yield() }
    let continuation = try #require(release)
    let newer = try fixture.control.requestStop()
    continuation.resume()
    await #expect(throws: BackendFailure.self) { try await operation.value }
    #expect(try fixture.control.stopRequest() == newer)
    #expect(service.launchPhase == .failed && registration.registrations == 1 && registration.removals == 1)
}

@Test @MainActor func launchRecoveryRechecksProcessReadinessAfterAsyncFinalValidation() async throws {
    let clock = LaunchClock()
    var ready = true, finalChecks = 0, phases: [AutomationLaunchPhase] = []
    await #expect(throws: BackendFailure.self) {
        try await clock.runner.ensureStarted(status: { .enabled }, validate: {}, isReady: { ready },
            validateReady: { finalChecks += 1; await Task.yield(); ready = false },
            requestStart: {}, rebind: {}, phaseChanged: { phases.append($0) })
    }
    #expect(finalChecks == 1 && !phases.contains(.running))
}
