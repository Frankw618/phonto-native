import AppKit
import Darwin
import Foundation

public struct AutomationLocationProducer: Codable, Equatable, Sendable {
    public let pid: Int32
    public let launchDate: Date
    public init(pid: Int32, launchDate: Date) { self.pid = pid; self.launchDate = launchDate }
}

public struct AutomationLocationAuthorizationTicket: Codable, Equatable, Sendable {
    public let version: Int
    public let requestID: UUID
    public let ownerUID: UInt32
    public let installation: AutomationAppIdentity
    public let manager: AutomationLocationProducer
    public let createdAt: Date
    public let expiresAt: Date
}

/// Permission evidence is deliberately separate from production configuration.
/// No coordinate or private wallpaper information is written into this record.
public struct AutomationLocationAuthorizationResult: Codable, Equatable, Sendable {
    public let version: Int
    public let requestID: UUID
    public let helper: AutomationLocationProducer
    public let helperBundleIdentifier: String
    public let authorization: String
    public let usableFix: Bool
    public let requestStartedAt: Date
    public let sampleAt: Date?
    public let horizontalAccuracy: Double?
    public let fixAgeSeconds: Double?
    public let completedAt: Date
    public let reason: String?
}

public struct AutomationLocationProbeTicket: Codable, Equatable, Sendable {
    public let version: Int
    public let requestID: UUID
    public let ownerUID: UInt32
    public let installation: AutomationAppIdentity
    public let manager: AutomationLocationProducer
    public let authorizationHelper: AutomationLocationProducer
    public let createdAt: Date
    public let expiresAt: Date
}

/// Written only by the validated probe while it owns probe.lock. The manager
/// uses this response to distinguish actual helper entry from registration.
public struct AutomationLocationProbeStartup: Codable, Equatable, Sendable {
    public let version: Int
    public let requestID: UUID
    public let ownerUID: UInt32
    public let installation: AutomationAppIdentity
    public let process: AutomationProcessIdentity
    public let helperBundleIdentifier: String
    public let startedAt: Date
}

/// Cached availability and a post-request sample are intentionally different.
public struct AutomationLocationProbeResult: Codable, Equatable, Sendable {
    public let version: Int
    public let requestID: UUID
    public let authorization: String
    public let managerExited: Bool
    public let authorizationHelperExited: Bool
    public let usableFix: Bool
    public let newSample: Bool
    public let requestStartedAt: Date?
    public let sampleAt: Date?
    public let horizontalAccuracy: Double?
    public let fixAgeSeconds: Double?
    public let completedAt: Date
    public let agentPID: Int32
    public let helperBundleIdentifier: String
    public let appVersion: String
    public let appBuild: String
    public let sourceSHA256: String
    public let reason: String?
}

/// Explicit location-only diagnostics. Creating this object has no native side
/// effects. Every mode uses the same nested helper executable and private root.
@MainActor
public final class AutomationLocationProbeService {
    public static let serviceLabel = "local.frank.phonto.manager.location-probe"
    public static let plistName = serviceLabel + ".plist"
    public static var defaultDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("phonto-location-probe-\(getuid())")
    }
    public var status: AutomationServiceStatus { registration.status }
    public var requiresCleanup: Bool {
        if status != .notRegistered && status != .notFound { return true }
        return (try? hasRetainedState()) ?? true
    }
    private let files: LocationProbeFiles
    private let registration: any AutomationServiceRegistration
    private let inspectIdentity: () throws -> AutomationAppIdentity
    private let makeStartupIdentity: () -> AutomationStartupIdentity
    private let confirmIdle: () throws -> Void
    private let maintenanceStateRoot: URL
    private let launchRecovery: AutomationLaunchRecovery
    private let requestProbeStart: () async throws -> Void
    private let startupProcessIsRunning: (AutomationProcessIdentity) throws -> Bool
    private let authorizationPIDIsRunning: (Int32) -> Bool?
    private var ownedAuthorization: AutomationLocationAuthorizationTicket?
    private var ownedAuthorizationHelper: AutomationLocationProducer?
    private var ownedAuthorizationPID: Int32?
    private var ownedAuthorizationLease: LocationProbeLeaseIdentity?

    public init(appURL: URL = Bundle.main.bundleURL, rootURL: URL = AutomationLocationProbeService.defaultDirectory,
                registration: (any AutomationServiceRegistration)? = nil,
                inspectIdentity: (() throws -> AutomationAppIdentity)? = nil,
                inspectStartupIdentity: (@MainActor () async throws -> AutomationAppIdentity)? = nil,
                inspectStartupMetadata: (() throws -> Data)? = nil,
                confirmIdle: (() throws -> Void)? = nil,
                maintenanceStateRoot: URL = AutomationStore.defaultDirectory.deletingLastPathComponent(),
                launchRecovery: AutomationLaunchRecovery? = nil,
                requestProbeStart: (() async throws -> Void)? = nil,
                startupProcessIsRunning: ((AutomationProcessIdentity) throws -> Bool)? = nil,
                authorizationPIDIsRunning: ((Int32) -> Bool?)? = nil) {
        files = LocationProbeFiles(root: rootURL)
        self.registration = registration ?? SystemAutomationRegistration(plistName: Self.plistName)
        self.inspectIdentity = inspectIdentity ?? { try AutomationInstallation.inspectAppIdentity(appURL: appURL) }
        makeStartupIdentity = { AutomationStartupIdentity(appURL: appURL,
            synchronousInspector: inspectIdentity, inspector: inspectStartupIdentity, metadata: inspectStartupMetadata) }
        self.confirmIdle = confirmIdle ?? Self.requireIdleProduction
        self.maintenanceStateRoot = maintenanceStateRoot
        self.launchRecovery = launchRecovery ?? AutomationLaunchRecovery()
        self.requestProbeStart = requestProbeStart ?? {
            try await AutomationLaunchRecovery.requestStart(serviceLabel: Self.serviceLabel)
        }
        self.startupProcessIsRunning = startupProcessIsRunning ?? { try $0.isRunning() }
        self.authorizationPIDIsRunning = authorizationPIDIsRunning ?? Self.authorizationPIDRunning
    }

    public func hasRetainedState() throws -> Bool {
        try UninstallFiles.rejectSymlinks(files.root)
        return try UninstallFiles.entryExists(files.root)
    }

    /// Production startup calls this again while it owns agent.lock. The early
    /// executable-entry check alone cannot exclude concurrent authorization.
    public static func requireNoRetainedState(directory: URL = defaultDirectory) throws {
        try UninstallFiles.rejectSymlinks(directory)
        guard try !UninstallFiles.entryExists(directory) else {
            throw AutomationInstallation.failure("Finish the retained location authorization/probe session before starting automation.")
        }
    }

    public func beginAuthorization(managerPID: Int32, managerLaunchDate: Date, now: Date = Date()) throws -> UUID {
        guard managerPID > 1, managerLaunchDate.timeIntervalSince1970.isFinite,
              status == .notRegistered || status == .notFound else {
            throw AutomationInstallation.failure("Finish the earlier location probe before requesting helper permission.")
        }
        return try withMaintenanceLease {
            let productionLease = try acquireProductionLease()
            defer { releaseAutomationLocationLease(productionLease) }
            try confirmIdle()
            let identity = try inspectIdentity()
            let lease = try files.lock(create: true)
            defer { releaseAutomationLocationLease(lease) }
            guard try files.onlyLeaseExists() else {
                throw AutomationInstallation.failure("An earlier location request has retained evidence. Finish its explicit cleanup first.")
            }
            let ticket = AutomationLocationAuthorizationTicket(version: 2, requestID: UUID(), ownerUID: getuid(),
                installation: identity, manager: .init(pid: managerPID, launchDate: managerLaunchDate),
                createdAt: now, expiresAt: now.addingTimeInterval(360))
            // Retain ownership before the atomic write: its final permission
            // step may fail after publishing the ticket. Cleanup still checks
            // the exact lease identity and ticket before removing anything.
            ownedAuthorizationLease = try LocationProbeLeaseIdentity(descriptor: lease)
            ownedAuthorization = ticket
            try files.write(ticket, name: "authorization-ticket.json")
            return ticket.requestID
        }
    }

    /// Lock order is operation.lock, agent.lock, then the isolated probe lease.
    /// Every acquisition is nonblocking; none stays held during a prompt.
    private func acquireProductionLease() throws -> Int32 {
        let root = maintenanceStateRoot.appendingPathComponent("automation")
        try UninstallFiles.rejectSymlinks(root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw AutomationInstallation.failure("Cannot inspect the automation lifecycle directory.") }
        defer { close(directory) }
        var rootInfo = stat()
        guard fstat(directory, &rootInfo) == 0, rootInfo.st_mode & S_IFMT == S_IFDIR, rootInfo.st_uid == getuid() else {
            throw AutomationInstallation.failure("The automation lifecycle directory is unsafe.")
        }
        let descriptor = openat(directory, "agent.lock", O_CREAT | O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw AutomationInstallation.failure("Cannot open the automation lifecycle lease.") }
        var info = stat(), current = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1 else {
            close(descriptor)
            throw AutomationInstallation.failure("The production automation lease is unsafe.")
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw AutomationInstallation.failure("A production automation instance is starting or still running.")
        }
        guard lstat(root.path, &current) == 0, current.st_mode & S_IFMT == S_IFDIR,
              current.st_dev == rootInfo.st_dev, current.st_ino == rootInfo.st_ino else {
            releaseAutomationLocationLease(descriptor)
            throw AutomationInstallation.failure("The production automation directory changed during acquisition.")
        }
        return descriptor
    }

    /// Ticket publication participates in the backend's existing maintenance
    /// transaction. This lease never starts a backend or edits wallpaper state.
    private func withMaintenanceLease<T>(_ body: () throws -> T) throws -> T {
        try UninstallFiles.rejectSymlinks(maintenanceStateRoot)
        try FileManager.default.createDirectory(at: maintenanceStateRoot, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let directory = open(maintenanceStateRoot.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw AutomationInstallation.failure("Cannot inspect the Phonto maintenance directory.") }
        defer { close(directory) }
        var rootInfo = stat()
        guard fstat(directory, &rootInfo) == 0, rootInfo.st_mode & S_IFMT == S_IFDIR, rootInfo.st_uid == getuid() else {
            throw AutomationInstallation.failure("The Phonto maintenance directory is unsafe.")
        }
        let descriptor = openat(directory, "operation.lock", O_CREAT | O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw AutomationInstallation.failure("Cannot inspect the Phonto operation lease.") }
        defer { close(descriptor) }
        var lockInfo = stat()
        guard fstat(descriptor, &lockInfo) == 0, lockInfo.st_mode & S_IFMT == S_IFREG,
              lockInfo.st_uid == getuid(), lockInfo.st_nlink == 1, flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw AutomationInstallation.failure("A Phonto write or maintenance operation is still active.")
        }
        defer { _ = flock(descriptor, LOCK_UN) }
        var marker = stat()
        let markerStatus = fstatat(directory, "maintenance.json", &marker, AT_SYMLINK_NOFOLLOW)
        guard markerStatus != 0, errno == ENOENT else {
            throw AutomationInstallation.failure("Finish the retained Phonto maintenance operation before authorizing location.")
        }
        func verifyDirectory() throws {
            var current = stat()
            guard lstat(maintenanceStateRoot.path, &current) == 0, current.st_mode & S_IFMT == S_IFDIR,
                  current.st_dev == rootInfo.st_dev, current.st_ino == rootInfo.st_ino else {
                throw AutomationInstallation.failure("The Phonto maintenance directory changed during authorization preparation.")
            }
        }
        try verifyDirectory()
        let result = try body()
        try verifyDirectory()
        return result
    }

    /// The manager launches the exact nested application through LaunchServices,
    /// waits for its natural exit, then verifies its coordinate-free response.
    public func authorizeHelper(managerPID: Int32, managerLaunchDate: Date) async throws -> AutomationLocationAuthorizationResult {
        try Task.checkCancellation()
        let request = try beginAuthorization(managerPID: managerPID, managerLaunchDate: managerLaunchDate)
        return try await withTaskCancellationHandler {
            try await launchAuthorizationHelper(request: request)
        } onCancel: {
            Task { @MainActor in try? self.cancelAuthorization(requestID: request) }
        }
    }

    private func launchAuthorizationHelper(request: UUID) async throws -> AutomationLocationAuthorizationResult {
        if Task.isCancelled { try cancelAuthorization(requestID: request); throw CancellationError() }
        let identity = try inspectIdentity()
        let helperURL = try AutomationInstallation.helperAppURL(in: URL(fileURLWithPath: identity.appPath))
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = ["--location-authorize", request.uuidString]
        configuration.activates = true
        configuration.createsNewApplicationInstance = true
        if Task.isCancelled { try cancelAuthorization(requestID: request); throw CancellationError() }
        let app = try await NSWorkspace.shared.openApplication(at: helperURL, configuration: configuration)
        let expected = try recordAuthorizationLaunch(pid: app.processIdentifier, launchDate: app.launchDate)
        let clock = ContinuousClock(), deadline = ContinuousClock.now.advanced(by: .seconds(365))
        var cancellationPublished = false
        while !app.isTerminated {
            if Task.isCancelled || clock.now >= deadline {
                if !cancellationPublished { try cancelAuthorization(requestID: request); cancellationPublished = true }
            }
            // Authorization mode contains no writer, but it still exits itself;
            // the manager never terminates a helper to complete a cancellation.
            if clock.now >= deadline.advanced(by: .seconds(10)) {
                throw AutomationInstallation.failure("The authorization helper has not finished. Its evidence was retained for explicit cleanup.")
            }
            // This wait deliberately outlives caller cancellation so the
            // authorization-only producer can observe its cancellation record.
            await Task.detached { try? await Task.sleep(for: .milliseconds(100)) }.value
        }
        guard let result = try readAuthorizationResult(), result.requestID == request, result.helper == expected,
              result.helperBundleIdentifier == AutomationInstallation.agentBundleID,
              try inspectIdentity() == identity else {
            throw AutomationInstallation.failure("The authorization result does not match the launched helper installation.")
        }
        if cancellationPublished { throw CancellationError() }
        return result
    }

    /// Capture the PID before validating optional LaunchServices metadata. An
    /// incomplete launch response must never make cleanup forget a live child.
    func recordAuthorizationLaunch(pid: Int32, launchDate: Date?) throws -> AutomationLocationProducer {
        guard ownedAuthorization != nil, pid > 1 else {
            throw AutomationInstallation.failure("The authorization launch has no owned process identity.")
        }
        ownedAuthorizationPID = pid
        guard let launchDate, launchDate.timeIntervalSince1970.isFinite else {
            throw AutomationInstallation.failure("The authorization helper has no verified launch identity.")
        }
        let producer = AutomationLocationProducer(pid: pid, launchDate: launchDate)
        ownedAuthorizationHelper = producer
        return producer
    }

    public func cancelAuthorization(requestID: UUID) throws {
        guard let ticket: AutomationLocationAuthorizationTicket = try files.read("authorization-ticket.json"),
              ticket.version == 2, ticket.requestID == requestID, ticket.ownerUID == getuid() else {
            throw AutomationInstallation.failure("The location cancellation no longer matches its authorization request.")
        }
        try files.write(LocationProbeNonce(version: 2, requestID: requestID), name: "cancelled.json")
    }

    /// Registration must happen while the manager is alive. The helper itself
    /// waits for both foreground producer instances to exit before acquisition.
    public func prepareAuthorizedProbe(requestID: UUID, now: Date = Date(),
        processIsRunning: ((AutomationLocationProducer) -> Bool?)? = nil) throws -> UUID {
        guard status == .notRegistered || status == .notFound else {
            throw AutomationInstallation.failure("The isolated location probe is already registered.")
        }
        try confirmIdle()
        let identity = try inspectIdentity()
        var lease = try files.lock(create: false)
        defer { if lease >= 0 { releaseAutomationLocationLease(lease) } }
        guard let authorization: AutomationLocationAuthorizationTicket = try files.read("authorization-ticket.json"),
              authorization.version == 2, authorization.requestID == requestID, authorization.ownerUID == getuid(),
              authorization.installation == identity,
              let consumed: LocationProbeNonce = try files.read("authorization-consumed.json"), consumed.version == 2,
              consumed.requestID == requestID,
              let result = try readAuthorizationResult(), result.requestID == requestID,
              result.authorization == AutomationLocationAuthorization.authorized.rawValue, result.usableFix,
              result.helperBundleIdentifier == AutomationInstallation.agentBundleID,
              now.timeIntervalSince(result.completedAt) >= -30, now.timeIntervalSince(result.completedAt) <= 300,
              (processIsRunning ?? Self.processRunning)(result.helper) == false,
              try !files.exists("cancelled.json"), try !files.exists("ticket.json") else {
            throw AutomationInstallation.failure("The helper must finish its own successful authorization before the background probe is prepared.")
        }
        let ticket = AutomationLocationProbeTicket(version: 2, requestID: requestID, ownerUID: getuid(),
            installation: identity, manager: authorization.manager, authorizationHelper: result.helper,
            createdAt: now, expiresAt: now.addingTimeInterval(300))
        try files.write(ticket, name: "ticket.json")
        releaseAutomationLocationLease(lease); lease = -1
        try registration.register()
        guard status == .enabled else {
            throw AutomationInstallation.failure("The isolated location probe is not enabled. Review service approval, then clean up this request.")
        }
        return requestID
    }

    /// Wait while the producing manager is alive. The probe publishes startup
    /// evidence before waiting for that manager to exit and beginning location.
    /// Only an unconsumed request can take the bounded recovery path.
    public func ensureProbeStarted(requestID: UUID,
        processIsRunning: ((AutomationLocationProducer) -> Bool?)? = nil,
        now: @escaping () -> Date = Date.init,
        phaseChanged: @escaping (AutomationLaunchPhase) -> Void = { _ in }) async throws {
        guard let expected: AutomationLocationProbeTicket = try files.read("ticket.json"),
              expected.requestID == requestID else {
            throw AutomationInstallation.failure("The background probe request changed before startup verification.")
        }
        let installation = makeStartupIdentity()
        func recordCancellation() throws {
            let current: AutomationLocationProbeTicket? = try files.read("ticket.json")
            if current == expected {
                try files.write(LocationProbeNonce(version: 2, requestID: requestID), name: "cancelled.json")
            }
        }
        let identity: AutomationAppIdentity
        do { identity = try await installation.prepare() }
        catch is CancellationError { try recordCancellation(); throw CancellationError() }
        let producers = processIsRunning ?? Self.processRunning
        func validate() throws {
            try Task.checkCancellation()
            try installation.observe()
            let current: AutomationLocationProbeTicket? = try files.read("ticket.json")
            guard current == expected, expected.version == 2, expected.ownerUID == getuid(),
                  expected.installation == identity,
                  Self.validLifetime(created: expected.createdAt, expires: expected.expiresAt, maximum: 300, now: now()),
                  producers(expected.manager) == true, producers(expected.authorizationHelper) == false,
                  try !files.exists("cancelled.json") else {
                throw AutomationInstallation.failure("The background probe request, producer, or installation changed during startup.")
            }
        }
        func verifyInstallation() async throws {
            try validate()
            try await installation.verify()
            try validate()
        }
        func isReady() throws -> Bool {
            try validate()
            let consumed: LocationProbeNonce? = try files.read("consumed.json")
            guard consumed == nil || (consumed?.version == 2 && consumed?.requestID == requestID) else {
                throw AutomationInstallation.failure("The background probe consumed a different request.")
            }
            guard let started = try readStartup() else {
                // consumed is written first. Give that same helper time to
                // publish its response, but never replay it during recovery.
                if try files.exists("result.json") {
                    throw AutomationInstallation.failure("The background probe ended without verified startup evidence.")
                }
                return false
            }
            let expectedPath = URL(fileURLWithPath: identity.appPath)
                .appendingPathComponent(AutomationInstallation.executablePath(forVersion: identity.version)).path
            guard consumed != nil, started.requestID == requestID, started.ownerUID == getuid(),
                  started.installation == identity, started.helperBundleIdentifier == AutomationInstallation.agentBundleID,
                  started.process.userID == getuid(), started.process.executablePath == expectedPath,
                  started.startedAt.timeIntervalSince1970.isFinite,
                  started.startedAt >= expected.createdAt.addingTimeInterval(-30),
                  started.startedAt <= now().addingTimeInterval(30) else {
                throw AutomationInstallation.failure("The background probe startup response does not match this request and installation.")
            }
            guard try startupProcessIsRunning(started.process) else {
                throw AutomationInstallation.failure("The background probe exited before its manager verified startup. Its request was preserved.")
            }
            return true
        }
        func requireUnused() throws -> Int32 {
            try validate()
            let lease = try files.lock(create: false)
            do {
                guard try !files.exists("consumed.json"), try !files.exists("started.json"),
                      try !files.exists("result.json") else {
                    throw AutomationInstallation.failure("The background probe already began. Its request cannot be replayed.")
                }
                try confirmIdle()
                return lease
            } catch {
                releaseAutomationLocationLease(lease)
                throw error
            }
        }
        do {
            try await launchRecovery.ensureStarted(status: { self.status }, validate: validate, isReady: isReady,
                validateReady: verifyInstallation,
                requestStart: {
                    try await verifyInstallation()
                    if try isReady() { return }
                    let lease = try requireUnused()
                    // kickstart without -k cannot kill a racing helper. Let it
                    // acquire the lease and publish its single-use response.
                    releaseAutomationLocationLease(lease)
                    try await self.requestProbeStart()
                }, rebind: {
                    try await verifyInstallation()
                    if try isReady() { return }
                    var lease = try requireUnused()
                    defer { if lease >= 0 { releaseAutomationLocationLease(lease) } }
                    // Keeping the lease closes the entry-versus-unregister race.
                    // A racing unconsumed helper cannot begin its work here.
                    try await self.registration.unregister()
                    guard self.status == .notRegistered || self.status == .notFound else {
                        throw AutomationInstallation.failure("The old background probe registration has not been removed.")
                    }
                    // Unregistration suspends, so metadata-only polling cannot
                    // authorize the next registration. Keep only the isolated
                    // probe admission lease while full verification runs; it
                    // never acquires that lease or holds rules/operation locks.
                    try await verifyInstallation()
                    guard self.status == .notRegistered || self.status == .notFound else {
                        throw AutomationInstallation.failure("The background probe registration changed during installation verification.")
                    }
                    try Task.checkCancellation()
                    try validate()
                    releaseAutomationLocationLease(lease); lease = -1
                    try self.registration.register()
                }, phaseChanged: phaseChanged)
        } catch is CancellationError {
            try recordCancellation()
            throw CancellationError()
        }
    }

    public func readStartup() throws -> AutomationLocationProbeStartup? {
        let result: AutomationLocationProbeStartup? = try files.read("started.json")
        guard result == nil || result?.version == 2 else {
            throw AutomationInstallation.failure("Unsupported background probe startup response.")
        }
        return result
    }

    public func readAuthorizationResult() throws -> AutomationLocationAuthorizationResult? {
        let result: AutomationLocationAuthorizationResult? = try files.read("authorization-result.json")
        guard result == nil || result?.version == 2 else { throw AutomationInstallation.failure("Unsupported helper authorization result.") }
        return result
    }

    /// Private UI data, deliberately separate from coordinate-free diagnostics.
    /// Call on the same owner after authorizeHelper finishes, before cleanup.
    /// No configuration or runtime document is changed by this read.
    public func readOwnedAuthorizationFix(now: Date = Date(), timeZone: TimeZone = .current,
        processIsRunning: ((AutomationLocationProducer) -> Bool?)? = nil) throws -> AutomationLocationFix? {
        guard let expected = ownedAuthorization else {
            throw AutomationInstallation.failure("No helper location request belongs to this manager instance.")
        }
        let lease = try files.lock(create: false)
        defer { releaseAutomationLocationLease(lease) }
        let current: AutomationLocationAuthorizationTicket? = try files.read("authorization-ticket.json")
        guard try LocationProbeLeaseIdentity(descriptor: lease) == ownedAuthorizationLease,
              current == expected, expected.version == 2, expected.ownerUID == getuid(),
              try inspectIdentity() == expected.installation,
              Self.validLifetime(created: expected.createdAt, expires: expected.expiresAt, maximum: 360, now: now),
              status == .notRegistered || status == .notFound,
              try !files.exists("ticket.json") else {
            throw AutomationInstallation.failure("The owned helper location request is no longer current.")
        }
        if let cancelled: LocationProbeNonce = try files.read("cancelled.json") {
            guard cancelled.version == 2, cancelled.requestID == expected.requestID else {
                throw AutomationInstallation.failure("The owned helper location cancellation changed.")
            }
            return nil
        }
        guard let result = try readAuthorizationResult() else { return nil }
        guard result.requestID == expected.requestID,
              result.helperBundleIdentifier == AutomationInstallation.agentBundleID,
              result.helper.pid > 1, result.helper.launchDate.timeIntervalSince1970.isFinite,
              ownedAuthorizationHelper == nil || result.helper == ownedAuthorizationHelper,
              (processIsRunning ?? Self.processRunning)(result.helper) == false else {
            throw AutomationInstallation.failure("The owned helper location result has no matching finished producer.")
        }
        guard result.authorization == AutomationLocationAuthorization.authorized.rawValue,
              result.usableFix, result.reason == nil else { return nil }
        let payload: LocationAuthorizationFix?
        do { payload = try files.read("authorization-fix.json") }
        catch { throw AutomationInstallation.failure("The private helper location data could not be verified.") }
        guard let payload else { return nil }
        guard payload.version == 2, payload.requestID == expected.requestID, payload.ownerUID == getuid(),
              payload.installation == expected.installation, payload.helper == result.helper,
              payload.helperBundleIdentifier == AutomationInstallation.agentBundleID,
              payload.completedAt == result.completedAt, payload.completedAt.timeIntervalSince1970.isFinite,
              payload.completedAt >= expected.createdAt.addingTimeInterval(-30),
              (-30...AutomationLocationPolicy.maximumFixAge).contains(now.timeIntervalSince(payload.completedAt)),
              payload.fix.isValid, payload.fix.timestamp == result.sampleAt,
              payload.fix.horizontalAccuracy == result.horizontalAccuracy,
              payload.fix.systemTimeZoneID == timeZone.identifier,
              (-30...AutomationLocationPolicy.maximumFixAge).contains(now.timeIntervalSince(payload.fix.timestamp)) else {
            throw AutomationInstallation.failure("The private helper location is stale or does not match this request.")
        }
        return payload.fix
    }

    public func readResult() throws -> AutomationLocationProbeResult? {
        let result: AutomationLocationProbeResult? = try files.read("result.json")
        guard result == nil || result?.version == 2 else { throw AutomationInstallation.failure("Unsupported location probe result; preserve it for explicit cleanup.") }
        return result
    }

    public func unregisterAndClean(timeout: Duration = .seconds(35)) async throws {
        guard status != .unknown else { throw AutomationInstallation.failure("The location probe registration state is unavailable.") }
        let lease = try hasRetainedState() ? try await waitForLease(timeout: timeout) : nil
        defer { if let lease { releaseAutomationLocationLease(lease) } }
        guard status != .unknown else { throw AutomationInstallation.failure("The location probe registration state changed during cleanup.") }
        if status != .notRegistered && status != .notFound { try await registration.unregister() }
        guard status == .notRegistered || status == .notFound else {
            throw AutomationInstallation.failure("The location probe has not been unregistered.")
        }
        if let lease { try files.removeOwnedState(heldLease: lease) }
        ownedAuthorization = nil; ownedAuthorizationHelper = nil; ownedAuthorizationLease = nil; ownedAuthorizationPID = nil
    }

    /// The editor cleans only the request published by this service instance.
    /// An earlier/competing manager's evidence is never adopted for removal.
    public func cleanupOwnedAuthorization(timeout: Duration = .seconds(35)) async throws {
        guard let expected = ownedAuthorization else { return }
        guard status == .notRegistered || status == .notFound else {
            throw AutomationInstallation.failure("A background probe registration prevents authorization-only cleanup.")
        }
        if let helper = ownedAuthorizationHelper {
            guard Self.processRunning(helper) == false else {
                throw AutomationInstallation.failure("The authorization helper has not finished naturally.")
            }
        } else if let pid = ownedAuthorizationPID, authorizationPIDIsRunning(pid) != false {
            throw AutomationInstallation.failure("The authorization helper's exit cannot be verified.")
        }
        // Also covers a failed LaunchServices call that never returned an app
        // object. Missing temporary files alone are not a process-exit proof.
        try confirmIdle()
        guard try hasRetainedState() else {
            ownedAuthorization = nil; ownedAuthorizationHelper = nil; ownedAuthorizationLease = nil; ownedAuthorizationPID = nil
            return
        }
        let lease = try await waitForLease(timeout: timeout)
        defer { releaseAutomationLocationLease(lease) }
        let current: AutomationLocationAuthorizationTicket? = try files.read("authorization-ticket.json")
        let ownsPublication: Bool
        if current == expected { ownsPublication = true }
        else if current == nil { ownsPublication = try files.onlyLeaseExists() }
        else { ownsPublication = false }
        guard try LocationProbeLeaseIdentity(descriptor: lease) == ownedAuthorizationLease,
              ownsPublication, status == .notRegistered || status == .notFound,
              try !files.exists("ticket.json") else {
            throw AutomationInstallation.failure("The authorization request changed; another request's evidence was preserved.")
        }
        try confirmIdle()
        try files.removeOwnedState(heldLease: lease)
        ownedAuthorization = nil; ownedAuthorizationHelper = nil; ownedAuthorizationLease = nil; ownedAuthorizationPID = nil
    }

    private func waitForLease(timeout: Duration) async throws -> Int32 {
        let clock = ContinuousClock(), deadline = ContinuousClock.now.advanced(by: timeout)
        while true {
            if let lease = try files.tryLock(create: false) { return lease }
            guard clock.now < deadline else {
                throw AutomationInstallation.failure("The location helper has not finished. Its request and registration were preserved.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// This entry never creates production runtime or a wallpaper backend.
    public static func runAuthorizationHelper(identity: AutomationAppIdentity, requestID: UUID,
        helper: AutomationLocationProducer, helperBundleIdentifier: String,
        directory: URL = defaultDirectory, provider: any AutomationLocationProviding,
        activate: @escaping @MainActor () async throws -> Void,
        cancelActivation: @escaping @MainActor () -> Void = {},
        isCancellationRequested: @escaping @MainActor () -> Bool = { false },
        processIsRunning: ((AutomationLocationProducer) -> Bool?)? = nil,
        now: @escaping () -> Date = Date.init) async throws {
        let files = LocationProbeFiles(root: directory), lease = try files.lock(create: false)
        defer { releaseAutomationLocationLease(lease) }
        let isRunning = processIsRunning ?? processRunning
        guard let ticket: AutomationLocationAuthorizationTicket = try files.read("authorization-ticket.json"),
              ticket.version == 2, ticket.requestID == requestID, ticket.ownerUID == getuid(),
              ticket.installation == identity, helper.pid > 1,
              helperBundleIdentifier == AutomationInstallation.agentBundleID,
              validLifetime(created: ticket.createdAt, expires: ticket.expiresAt, maximum: 360, now: now()),
              isRunning(ticket.manager) == true, try !files.exists("authorization-consumed.json"),
              try !files.exists("cancelled.json") else {
            throw AutomationInstallation.failure("No current, unused helper authorization request matches this installation and producer.")
        }
        try files.write(LocationProbeNonce(version: 2, requestID: requestID), name: "authorization-consumed.json")
        let clock = ContinuousClock(), deadline = ContinuousClock.now.advanced(by: .seconds(min(360, ticket.expiresAt.timeIntervalSince(now()))))
        var interruption: String?
        func interruptionReason() throws -> String? {
            let current: AutomationLocationAuthorizationTicket? = try files.read("authorization-ticket.json")
            guard current == ticket else { return "authorization_state_changed" }
            if let cancelled: LocationProbeNonce = try files.read("cancelled.json") {
                return cancelled.version == 2 && cancelled.requestID == requestID
                    ? "authorization_cancelled" : "authorization_state_changed"
            }
            if Task.isCancelled || isCancellationRequested() { return "authorization_cancelled" }
            if isRunning(ticket.manager) != true { return "manager_exited_during_authorization" }
            if clock.now >= deadline || now() >= ticket.expiresAt { return "authorization_expired" }
            return nil
        }
        let monitor = Task { @MainActor in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                do {
                    interruption = try interruptionReason()
                    if interruption != nil { cancelActivation(); provider.cancel(); return }
                } catch { interruption = "authorization_state_changed"; cancelActivation(); provider.cancel(); return }
            }
        }
        defer { monitor.cancel(); provider.cancel() }
        let started = now()
        var update: AutomationLocationUpdate?, reason: String?
        do {
            try await activate()
            try AutomationInstallation.validate(identity)
            if interruption == nil { interruption = try interruptionReason() }
            guard interruption == nil, !isCancellationRequested(), !Task.isCancelled else { throw CancellationError() }
            update = await provider.request(allowAuthorizationPrompt: true)
            try AutomationInstallation.validate(identity)
            if let interruption { reason = interruption }
            else { reason = try interruptionReason() }
        } catch is CancellationError { reason = interruption ?? "authorization_cancelled" }
        catch { reason = "authorization_failed" }
        let observed = sample(update, now: now())
        let result = AutomationLocationAuthorizationResult(version: 2, requestID: requestID,
            helper: helper, helperBundleIdentifier: helperBundleIdentifier, authorization: provider.authorization.rawValue,
            usableFix: reason == nil && observed.usable && provider.authorization == .authorized, requestStartedAt: started,
            sampleAt: observed.date, horizontalAccuracy: observed.accuracy, fixAgeSeconds: observed.age,
            completedAt: now(), reason: reason ?? observed.reason)
        if result.usableFix, case .fix(let fix)? = update {
            try files.write(LocationAuthorizationFix(version: 2, requestID: requestID, ownerUID: getuid(),
                installation: identity, helper: helper, helperBundleIdentifier: helperBundleIdentifier,
                completedAt: result.completedAt, fix: fix), name: "authorization-fix.json")
        }
        try files.write(result, name: "authorization-result.json")
    }

    public static func runHelper(identity: AutomationAppIdentity,
        directory: URL = defaultDirectory, provider: any AutomationLocationProviding,
        helperBundleIdentifier: String = AutomationInstallation.agentBundleID,
        processIsRunning: ((AutomationLocationProducer) -> Bool?)? = nil,
        captureProcess: (() throws -> AutomationProcessIdentity)? = nil,
        now: @escaping () -> Date = Date.init) async throws {
        let files = LocationProbeFiles(root: directory), lease = try files.lock(create: false)
        defer { releaseAutomationLocationLease(lease); provider.cancel() }
        guard let ticket: AutomationLocationProbeTicket = try files.read("ticket.json"),
              ticket.version == 2, ticket.ownerUID == getuid(), ticket.installation == identity,
              helperBundleIdentifier == AutomationInstallation.agentBundleID,
              validLifetime(created: ticket.createdAt, expires: ticket.expiresAt, maximum: 300, now: now()),
              try !files.exists("consumed.json"), try !files.exists("cancelled.json") else {
            throw AutomationInstallation.failure("No current, unused background location ticket matches this installation.")
        }
        try files.write(LocationProbeNonce(version: 2, requestID: ticket.requestID), name: "consumed.json")
        let process = try (captureProcess ?? AutomationProcessIdentity.current)()
        try files.write(AutomationLocationProbeStartup(version: 2, requestID: ticket.requestID,
            ownerUID: getuid(), installation: identity, process: process,
            helperBundleIdentifier: helperBundleIdentifier, startedAt: now()), name: "started.json")
        let isRunning = processIsRunning ?? processRunning
        let clock = ContinuousClock(), deadline = ContinuousClock.now.advanced(by: .seconds(min(300, ticket.expiresAt.timeIntervalSince(now()))))
        var managerExited = false, authorizationExited = false
        var reason: String?
        var interruption: String?
        func interruptionReason() -> String? {
            do {
                let current: AutomationLocationProbeTicket? = try files.read("ticket.json")
                guard current == ticket else { return "probe_state_changed" }
                if let cancelled: LocationProbeNonce = try files.read("cancelled.json") {
                    return cancelled.version == 2 && cancelled.requestID == ticket.requestID
                        ? "probe_cancelled" : "probe_state_changed"
                }
            } catch { return "probe_state_changed" }
            if clock.now >= deadline || now() >= ticket.expiresAt { return "probe_expired" }
            return nil
        }
        let monitor = Task { @MainActor in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                interruption = interruptionReason()
                if interruption != nil { provider.cancel(); return }
            }
        }
        defer { monitor.cancel() }
        while true {
            if let interruption { reason = interruption; break }
            guard clock.now < deadline, now() < ticket.expiresAt else { reason = "producer_exit_timeout"; break }
            guard let manager = isRunning(ticket.manager), let authorizer = isRunning(ticket.authorizationHelper) else {
                reason = "producer_identity_unavailable"; break
            }
            managerExited = !manager; authorizationExited = !authorizer
            if managerExited && authorizationExited { break }
            try await Task.sleep(for: .milliseconds(200))
        }
        var update: AutomationLocationUpdate?, started: Date?
        if reason == nil {
            try AutomationInstallation.validate(identity)
            started = now()
            update = await provider.requestNewSample(after: started!)
            try AutomationInstallation.validate(identity)
            reason = interruption ?? interruptionReason()
        }
        let observed = sample(update, now: now())
        let usable = reason == nil && observed.usable
        let newSample = usable && observed.date.map { $0 > (started ?? .distantFuture) } == true
        try files.write(AutomationLocationProbeResult(version: 2, requestID: ticket.requestID,
            authorization: provider.authorization.rawValue, managerExited: managerExited,
            authorizationHelperExited: authorizationExited, usableFix: usable,
            newSample: newSample, requestStartedAt: started, sampleAt: observed.date,
            horizontalAccuracy: observed.accuracy, fixAgeSeconds: observed.age, completedAt: now(),
            agentPID: process.pid, helperBundleIdentifier: helperBundleIdentifier,
            appVersion: identity.version, appBuild: identity.build, sourceSHA256: identity.sourceSHA256,
            reason: reason ?? observed.reason ?? (newSample ? nil : "cached_sample_only")), name: "result.json")
    }

    static func processRunning(_ producer: AutomationLocationProducer) -> Bool? {
        guard producer.pid > 1, producer.launchDate.timeIntervalSince1970.isFinite else { return nil }
        if let app = NSRunningApplication(processIdentifier: producer.pid), let launched = app.launchDate {
            return launched == producer.launchDate
        }
        if kill(producer.pid, 0) != 0, errno == ESRCH { return false }
        return nil
    }

    private static func authorizationPIDRunning(_ pid: Int32) -> Bool? {
        guard pid > 1 else { return nil }
        if kill(pid, 0) == 0 { return true }
        return errno == ESRCH ? false : nil
    }

    private static func requireIdleProduction() throws {
        let status = SystemAutomationRegistration().status
        guard status == .notRegistered || status == .notFound else {
            throw AutomationInstallation.failure("Disable and drain automatic switching before a location authorization probe.")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-x", "PhontoAutomationAgent"]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        guard process.terminationStatus == 1 else { throw AutomationInstallation.failure("A helper is still running or cannot be inspected.") }
        try AutomationInstallation.requireNoBackendWriters(stateRoot: AutomationStore.defaultDirectory.deletingLastPathComponent())
    }

    private static func validLifetime(created: Date, expires: Date, maximum: Double, now: Date) -> Bool {
        created.timeIntervalSince1970.isFinite && expires.timeIntervalSince1970.isFinite &&
        expires.timeIntervalSince(created) > 0 && expires.timeIntervalSince(created) <= maximum &&
        now >= created.addingTimeInterval(-30) && now < expires
    }

    private static func sample(_ update: AutomationLocationUpdate?, now: Date)
        -> (usable: Bool, date: Date?, accuracy: Double?, age: Double?, reason: String?) {
        guard let update else { return (false, nil, nil, nil, "no_location_result") }
        switch update {
        case .fix(let fix):
            let age = now.timeIntervalSince(fix.timestamp)
            let valid = fix.isValid && (-30...300).contains(age)
            return (valid, fix.timestamp, fix.horizontalAccuracy.isFinite ? fix.horizontalAccuracy : nil,
                    age.isFinite ? age : nil, valid ? nil : "stale_or_invalid_fix")
        case .denied: return (false, nil, nil, nil, "location_denied")
        case .failed: return (false, nil, nil, nil, "location_request_failed")
        case .unavailable: return (false, nil, nil, nil, "location_unavailable")
        }
    }
}

private struct LocationProbeNonce: Codable { let version: Int; let requestID: UUID }

/// This ephemeral file is an application data channel, never a diagnostic
/// response or log payload. Only the owner can read it into its unsaved draft.
private struct LocationAuthorizationFix: Codable {
    let version: Int
    let requestID: UUID
    let ownerUID: UInt32
    let installation: AutomationAppIdentity
    let helper: AutomationLocationProducer
    let helperBundleIdentifier: String
    let completedAt: Date
    let fix: AutomationLocationFix
}

private struct LocationProbeLeaseIdentity: Equatable {
    let device: UInt64
    let inode: UInt64
    init(descriptor: Int32) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1 else {
            throw AutomationInstallation.failure("The location request lease cannot establish ownership.")
        }
        device = UInt64(info.st_dev); inode = info.st_ino
    }
}

private struct LocationProbeFiles {
    let root: URL
    private let allowed: Set<String> = ["probe.lock", "authorization-ticket.json", "authorization-consumed.json",
        "authorization-result.json", "authorization-fix.json", "cancelled.json", "ticket.json", "consumed.json", "started.json", "result.json"]

    func lock(create: Bool) throws -> Int32 {
        guard let descriptor = try tryLock(create: create) else {
            throw AutomationInstallation.failure("The location request is active; wait for its helper to finish.")
        }
        return descriptor
    }

    func tryLock(create: Bool) throws -> Int32? {
        try UninstallFiles.rejectSymlinks(root)
        if create { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        var info = stat()
        guard lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
            throw AutomationInstallation.failure("The isolated location probe directory is missing or unsafe.")
        }
        let path = root.appendingPathComponent("probe.lock")
        try UninstallFiles.rejectSymlinks(path)
        let fd = open(path.path, O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC | (create ? O_CREAT : 0), 0o600)
        guard fd >= 0 else { throw AutomationInstallation.failure("Cannot open the location probe lease.") }
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_nlink == 1 else {
            close(fd); throw AutomationInstallation.failure("The location request is active or its lease is unsafe.")
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let failure = errno
            close(fd)
            if failure == EWOULDBLOCK || failure == EAGAIN { return nil }
            throw AutomationInstallation.failure("The location request lease cannot be inspected.")
        }
        return fd
    }

    func exists(_ name: String) throws -> Bool {
        let path = root.appendingPathComponent(name)
        try UninstallFiles.rejectSymlinks(path)
        return try UninstallFiles.entryExists(path)
    }
    func onlyLeaseExists() throws -> Bool { try FileManager.default.contentsOfDirectory(atPath: root.path).allSatisfy { $0 == "probe.lock" } }
    func read<T: Decodable>(_ name: String) throws -> T? {
        guard try exists(name) else { return nil }
        let path = root.appendingPathComponent(name)
        var info = stat()
        guard lstat(path.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1, info.st_size <= 65536 else {
            throw AutomationInstallation.failure("Invalid isolated location request record.")
        }
        if name == "authorization-fix.json" {
            try requirePrivateDirectory()
            guard info.st_mode & 0o077 == 0 else {
                throw AutomationInstallation.failure("Private helper location permissions are unsafe.")
            }
        }
        return try JSONDecoder().decode(T.self, from: Data(contentsOf: path))
    }
    func write<T: Encodable>(_ value: T, name: String) throws {
        guard allowed.contains(name), name != "probe.lock" else { throw AutomationInstallation.failure("Invalid location record name.") }
        let path = root.appendingPathComponent(name)
        try UninstallFiles.rejectSymlinks(path)
        // The private directory protects contents even before the atomic
        // writer's final file-permission adjustment completes.
        if name == "authorization-fix.json" { try requirePrivateDirectory() }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(value).write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }
    private func requirePrivateDirectory() throws {
        var info = stat()
        guard lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw AutomationInstallation.failure("The private helper location directory has unsafe permissions.")
        }
    }
    func removeOwnedState(heldLease: Int32) throws {
        try UninstallFiles.rejectSymlinks(root)
        guard try UninstallFiles.entryExists(root) else { return }
        var held = stat(), named = stat()
        guard fstat(heldLease, &held) == 0, lstat(root.appendingPathComponent("probe.lock").path, &named) == 0,
              held.st_mode & S_IFMT == S_IFREG, held.st_uid == getuid(), held.st_nlink == 1,
              held.st_dev == named.st_dev, held.st_ino == named.st_ino else {
            throw AutomationInstallation.failure("The owned location lease changed before cleanup.")
        }
        let snapshot = try UninstallFiles.captureTree(root)
        let children = try FileManager.default.contentsOfDirectory(atPath: root.path)
        guard Set(children).isSubset(of: allowed) else { throw AutomationInstallation.failure("Unknown location request files were preserved.") }
        for name in children where name != "probe.lock" {
            let value: [String: ProbeJSONValue]? = try read(name)
            // v1 is cleanup-only compatibility; it never authorizes a v2 request.
            let versions: Set<Double> = ["ticket.json", "consumed.json", "result.json"].contains(name) ? [1, 2] : [2]
            guard case .number(let version) = value?["version"], versions.contains(version) else {
                throw AutomationInstallation.failure("Unknown location record version was preserved.")
            }
        }
        try UninstallFiles.preflightRemoval(snapshot)
        try UninstallFiles.removeTree(snapshot, last: ["probe.lock"])
    }
}

private enum ProbeJSONValue: Decodable, Equatable {
    case number(Double), ignored
    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let number = try? value.decode(Double.self) { self = .number(number) }
        else { self = .ignored }
    }
}

/// Release only a successfully acquired flock. A duplicated descriptor may
/// outlive this owner briefly while another thread is spawning a subprocess.
func releaseAutomationLocationLease(_ descriptor: Int32) {
    _ = flock(descriptor, LOCK_UN)
    close(descriptor)
}
