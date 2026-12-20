import Foundation
import Darwin
import ServiceManagement

public enum AutomationServiceStatus: String, Sendable {
    case notRegistered, enabled, requiresApproval, notFound, unknown
}

@MainActor
public protocol AutomationServiceRegistration: AnyObject {
    var status: AutomationServiceStatus { get }
    func register() throws
    func unregister() async throws
}

@MainActor
public protocol AutomationServiceManaging: AnyObject {
    var status: AutomationServiceStatus { get }
    var launchPhase: AutomationLaunchPhase { get }
    var launchPhaseChanged: (@MainActor (AutomationLaunchPhase) -> Void)? { get set }
    func enable() async throws
    func enable(validating validateIntent: @escaping @MainActor () throws -> Void) async throws
    @discardableResult
    func stopAndUnregister(timeout: Duration) async throws -> AutomationStopRequest?
}

public extension AutomationServiceManaging {
    var launchPhase: AutomationLaunchPhase { .idle }
    var launchPhaseChanged: (@MainActor (AutomationLaunchPhase) -> Void)? {
        get { nil }
        set {}
    }
    func enable(validating validateIntent: @escaping @MainActor () throws -> Void) async throws {
        try validateIntent()
        try await enable()
        try validateIntent()
    }
}

@MainActor
final class SystemAutomationRegistration: AutomationServiceRegistration {
    private let plistName: String
    private lazy var installedService = SMAppService.agent(plistName: plistName)
    init(plistName: String = AutomationInstallation.plistName) { self.plistName = plistName }

    // Even constructing/querying a service from a copy can associate its
    // parent with the production label. Check the running image first, and
    // check again on each access in case the bundle was moved.
    private func service() throws -> SMAppService {
        guard AutomationInstallation.isInstalledManager else {
            throw AutomationInstallation.failure("Manage background services from /Applications/Phonto.app.")
        }
        return installedService
    }

    var status: AutomationServiceStatus {
        guard let service = try? service() else { return .unknown }
        return switch service.status {
        case .notRegistered: .notRegistered
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notFound: .notFound
        @unknown default: .unknown
        }
    }
    func register() throws { try service().register() }
    func unregister() async throws { try await service().unregister() }
}

/// Registration is deliberately separate from rule persistence. The caller
/// saves enabled=false before stopping, and never unregisters a writing agent.
@MainActor
public final class AutomationService: AutomationServiceManaging {
    public let control: AutomationControl
    public let appURL: URL
    private let service: any AutomationServiceRegistration
    private let makeStartupIdentity: () -> AutomationStartupIdentity
    private let confirmNoWriters: () throws -> Void
    private let confirmNoLocationSetup: () throws -> Void
    private let inspectProcess: (Int32) throws -> AutomationProcessIdentity?
    private let readyOverride: ((AutomationAppIdentity, UUID?) throws -> Bool)?
    private let requestStart: () async throws -> Void
    private let recovery: AutomationLaunchRecovery
    private var enabling: UUID?
    public private(set) var launchPhase: AutomationLaunchPhase = .idle
    public var launchPhaseChanged: (@MainActor (AutomationLaunchPhase) -> Void)?

    public init(rootURL: URL, appURL: URL = Bundle.main.bundleURL,
                registration: (any AutomationServiceRegistration)? = nil,
                inspectIdentity: (() throws -> AutomationAppIdentity)? = nil,
                inspectStartupIdentity: (@MainActor () async throws -> AutomationAppIdentity)? = nil,
                inspectStartupMetadata: (() throws -> Data)? = nil,
                confirmNoWriters: (() throws -> Void)? = nil,
                confirmNoLocationSetup: (() throws -> Void)? = nil,
                recovery: AutomationLaunchRecovery = .init(),
                requestStart: (() async throws -> Void)? = nil,
                inspectProcess: ((Int32) throws -> AutomationProcessIdentity?)? = nil,
                isReady: ((AutomationAppIdentity, UUID?) throws -> Bool)? = nil) {
        control = AutomationControl(rootURL: rootURL)
        self.appURL = appURL
        service = registration ?? SystemAutomationRegistration()
        makeStartupIdentity = { AutomationStartupIdentity(appURL: appURL,
            synchronousInspector: inspectIdentity, inspector: inspectStartupIdentity, metadata: inspectStartupMetadata) }
        self.confirmNoWriters = confirmNoWriters ?? { try AutomationInstallation.requireNoBackendWriters(stateRoot: rootURL.deletingLastPathComponent()) }
        self.confirmNoLocationSetup = confirmNoLocationSetup ?? {
            guard !AutomationLocationProbeService(appURL: appURL).requiresCleanup else {
                throw AutomationInstallation.failure("Finish the location authorization or probe before starting automation.")
            }
        }
        self.recovery = recovery
        self.requestStart = requestStart ?? { try await AutomationLaunchRecovery.requestStart(serviceLabel: AutomationInstallation.serviceLabel) }
        self.inspectProcess = inspectProcess ?? { try AutomationProcessIdentity.capture(pid: $0) }
        readyOverride = isReady
    }

    public var status: AutomationServiceStatus { service.status }

    public func enable() async throws { try await enable(validating: {}) }

    public func enable(validating validateIntent: @escaping @MainActor () throws -> Void) async throws {
        guard enabling == nil else { throw AutomationInstallation.failure("A background startup attempt is already active.") }
        guard status == .notRegistered || status == .notFound else {
            throw AutomationInstallation.failure("Automation must be fully disabled before enabling it again.")
        }
        let attempt = UUID()
        enabling = attempt
        defer { if enabling == attempt { enabling = nil } }
        let storage = AutomationStore(rootURL: control.rootURL)
        var expectedStop: AutomationStopRequest?
        var registrationAttempted = false
        do {
            try Task.checkCancellation()
            expectedStop = try control.stopRequest()
            try validateIntent()
            try storage.requireNoMaintenance()
            try confirmNoLocationSetup()
            guard let rules = try storage.loadRules(), rules.globalEnabled else {
                throw AutomationInstallation.failure("Save the enabled automation settings before starting its background service.")
            }
            let installation = makeStartupIdentity()
            let identity = try await installation.prepare()
            try Task.checkCancellation()
            guard enabling == attempt else { throw CancellationError() }
            try validateIntent()
            try storage.requireNoMaintenance()
            guard try storage.loadRules() == rules else { throw AutomationStoreError.revisionConflict }
            guard try control.stopRequest() == expectedStop else {
                throw AutomationInstallation.failure("The background stop intent changed during startup.")
            }
            try confirmNoLocationSetup()
            let previousSession = try control.session()
            guard try !control.recordedProcessIsAlive() else {
                throw AutomationInstallation.failure("An automation process is still running. Wait for it to stop before enabling automation.")
            }
            try confirmNoWriters()

            func validate() throws {
                try Task.checkCancellation()
                guard enabling == attempt else { throw CancellationError() }
                try validateIntent()
                try storage.requireNoMaintenance()
                try installation.observe()
                guard try storage.loadRules() == rules else { throw AutomationStoreError.revisionConflict }
                guard try control.stopRequest() == expectedStop else {
                    throw AutomationInstallation.failure("The background stop intent changed during startup.")
                }
                try confirmNoLocationSetup()
            }
            func verifyInstallation() async throws {
                try validate()
                try await installation.verify()
                try validate()
            }
            func register() async throws {
                // Initial preparation already performed the complete check.
                // A rebind follows awaited shutdown and needs a fresh one.
                if registrationAttempted { try await verifyInstallation() }
                try storage.withRulesSnapshot(expected: rules) {
                    try validate()
                    guard status == .notRegistered || status == .notFound else {
                        throw AutomationInstallation.failure("Background registration changed during startup.")
                    }
                    try control.prepareForEnableUnderRulesLease(expecting: expectedStop)
                    expectedStop = nil
                    try control.recordServiceState(registered: true)
                    registrationAttempted = true
                    try service.register()
                    try validate()
                    guard status == .enabled else {
                        throw AutomationInstallation.failure("The background service is not enabled. Review Phonto in System Settings > General > Login Items & Extensions.")
                    }
                }
            }
            func isReady() throws -> Bool {
                if let readyOverride { return try readyOverride(identity, previousSession?.instanceID) }
                return try control.verifiedRunningSession(expectedInstallation: identity,
                    excludingInstanceID: previousSession?.instanceID, inspectProcess: inspectProcess) != nil
            }
            setPhase(.starting)
            try await register()
            try await recovery.ensureStarted(status: { self.status }, validate: validate, isReady: isReady,
                validateReady: verifyInstallation,
                requestStart: {
                    try await verifyInstallation()
                    if try isReady() { return }
                    // An occupied session is not a failed-to-launch helper.
                    // Do not apply launch recovery to unresponsive running code.
                    guard try !self.control.recordedProcessIsAlive() else {
                        throw AutomationInstallation.failure("A background process exists without matching startup evidence. Disable it safely before retrying.")
                    }
                    try self.confirmNoWriters()
                    try validate()
                    try await self.requestStart()
                    try validate()
                }, rebind: {
                    try await verifyInstallation()
                    if try isReady() { return }
                    let request = try storage.withRulesSnapshot(expected: rules) {
                        try validate()
                        let request = try self.control.requestStopUnderRulesLease()
                        expectedStop = request
                        return request
                    }
                    try await self.finishStop(request, timeout: .seconds(30))
                    try validate()
                    try await register()
                }, phaseChanged: { self.setPhase($0) })
            try validate()
        } catch {
            if enabling == attempt {
                setPhase(.failed)
                if registrationAttempted {
                    // The caller may be cancelled. Finish the stop protocol in
                    // an independent task; a started writer is never cancelled.
                    // Preserve an existing stop request from another controller.
                    let cleanupError = await Task { @MainActor () -> Error? in
                        do {
                            let clock = ContinuousClock()
                            let deadline = clock.now.advanced(by: .seconds(30))
                            let request = try await self.acquireStop(reusingExisting: true, deadline: deadline)
                            // Keep an approval-pending item visible in System
                            // Settings. The durable stop prevents a later grant
                            // from starting rules without another explicit enable.
                            if self.status == .requiresApproval { return nil }
                            try await self.finishStop(request, timeout: max(.zero, clock.now.duration(to: deadline)))
                            return nil
                        } catch { return error }
                    }.value
                    if let cleanupError {
                        throw AutomationInstallation.failure("Background startup failed: \(error.localizedDescription) Background shutdown also needs attention: \(cleanupError.localizedDescription)")
                    }
                }
            }
            throw error
        }
    }

    private func setPhase(_ value: AutomationLaunchPhase) {
        launchPhase = value
        launchPhaseChanged?(value)
    }

    @discardableResult
    public func stopAndUnregister(timeout: Duration = .seconds(30)) async throws -> AutomationStopRequest? {
        // An uninstalled copy must not even publish a durable stop intent.
        if service is SystemAutomationRegistration, !AutomationInstallation.isInstalledManager {
            throw AutomationInstallation.failure("Manage background services from /Applications/Phonto.app.")
        }
        enabling = nil
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        let request = try await acquireStop(reusingExisting: false, deadline: deadline)
        try await finishStop(request, timeout: max(.zero, clock.now.duration(to: deadline)))
        setPhase(.idle)
        return request
    }

    private func acquireStop(reusingExisting: Bool, deadline: ContinuousClock.Instant) async throws -> AutomationStopRequest {
        let clock = ContinuousClock()
        while true {
            try Task.checkCancellation()
            do { return try reusingExisting ? control.ensureStopRequest() : control.requestStop() }
            catch AutomationStoreError.lockUnavailable {
                let remaining = clock.now.duration(to: deadline)
                guard remaining > .zero else {
                    throw AutomationInstallation.failure("A configuration operation prevented the stop request from being saved. Registration was preserved; retry disabling automation.")
                }
                try await Task.sleep(for: min(.milliseconds(50), remaining))
            }
        }
    }

    private func finishStop(_ request: AutomationStopRequest, timeout: Duration) async throws {
        // Stop authority belongs to the running session, not today's app bytes.
        // An external move/rebuild must not prevent the old agent from draining.
        // Conversely, a replacement agent cannot acknowledge for this session.
        let expectedSession = try control.session()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while true {
            guard try control.session() == expectedSession,
                  try control.stopRequest()?.requestID == request.requestID else {
                throw AutomationInstallation.failure("The automation session or stop request changed while stopping. New work remains blocked; retry disabling automation.")
            }
            if let expectedSession, try control.hasAcknowledgment(for: request, session: expectedSession) { break }
            // An unapproved or failed-to-launch service cannot produce an ack.
            // The durable stop barrier closes the startup race; additionally
            // prove no recorded agent or backend write is still in progress.
            if status != .unknown, try !control.recordedProcessIsAlive() {
                try confirmNoWriters()
                break
            }
            guard clock.now < deadline else {
                throw AutomationInstallation.failure("Automation has not confirmed that its current operation finished. It remains stopped for new work; registration was preserved.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard try control.session() == expectedSession,
              try control.stopRequest()?.requestID == request.requestID else {
            throw AutomationInstallation.failure("The automation session or stop request changed before removal. Retry disabling automation.")
        }
        // unregister terminates the helper. Require the matching drained session
        // or proven writer absence; timeout/cancellation never calls it.
        guard status != .unknown else {
            throw AutomationInstallation.failure("The system cannot determine the background service state. Registration was preserved.")
        }
        if status != .notRegistered { try await service.unregister() }
        // Registration removal is not process-exit evidence. A drained helper
        // may still be unwinding; leave its durable stop in place and observe
        // natural exit plus lease release without sending any signal.
        while true {
            guard try control.session() == expectedSession,
                  try control.stopRequest()?.requestID == request.requestID else {
                throw AutomationInstallation.failure("The automation session or stop intent changed while waiting for helper exit. The newer intent was preserved; retry disabling automation.")
            }
            guard status == .notRegistered else {
                throw AutomationInstallation.failure("The system has not confirmed background-service removal. Keep Phonto installed and retry disabling automation.")
            }
            if try agentHasExited(expectedSession), try agentLeaseIsReleased() { break }
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else {
                throw AutomationInstallation.failure("The background registration was removed, but the helper has not finished exiting. New work remains stopped; wait and retry disabling automation.")
            }
            try await Task.sleep(for: min(.milliseconds(100), remaining))
        }
        try AutomationStore(rootURL: control.rootURL).withRulesLease {
            guard try control.session() == expectedSession,
                  try control.stopRequest()?.requestID == request.requestID else {
                throw AutomationInstallation.failure("The automation session or stop intent changed while removing its registration. The newer intent was preserved; review and retry disabling automation.")
            }
            guard status == .notRegistered else {
                throw AutomationInstallation.failure("The system has not confirmed background-service removal. Keep Phonto installed and retry disabling automation.")
            }
            try control.recordServiceState(registered: false)
        }
    }

    private func agentHasExited(_ session: AutomationAgentSession?) throws -> Bool {
        guard let session else { return true }
        guard session.pid > 1 else { throw AutomationInstallation.failure("Invalid automation process identity during shutdown.") }
        let current = try inspectProcess(session.pid)
        if let expected = session.process {
            guard expected.pid == session.pid else {
                throw AutomationInstallation.failure("The automation process identity is inconsistent during shutdown.")
            }
            guard let current else { return true }
            // A reused PID belongs to a different process. A moved executable
            // path alone does not prove exit of the same process instance.
            return current.pid != expected.pid || current.userID != expected.userID
                || current.startSeconds != expected.startSeconds
                || current.startMicroseconds != expected.startMicroseconds
        }
        // Legacy receipts lack process birth identity, so conservatively wait
        // until their recorded PID is absent.
        return current == nil
    }

    private func agentLeaseIsReleased() throws -> Bool {
        let path = control.rootURL.appendingPathComponent("agent.lock")
        try UninstallFiles.rejectSymlinks(path)
        let descriptor = open(path.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return true }
            throw AutomationInstallation.failure("Cannot inspect the automation lease after removing its registration.")
        }
        defer { close(descriptor) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_uid == getuid(), metadata.st_nlink == 1 else {
            throw AutomationInstallation.failure("Invalid automation lease after removing its registration.")
        }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(descriptor, LOCK_UN)
            return true
        }
        if errno == EWOULDBLOCK || errno == EAGAIN { return false }
        throw AutomationInstallation.failure("Cannot determine whether the automation lease was released.")
    }
}
