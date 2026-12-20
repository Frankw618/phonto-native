import CryptoKit
import Darwin
import Foundation
import MachO

/// Pins the installed app and both executables. A rebuilt or moved app requires
/// a fresh session instead of silently changing the agent's write authority.
public struct AutomationAppIdentity: Codable, Equatable, Sendable {
    public let appPath: String
    public let version: String
    public let build: String
    public let sourceSHA256: String
    public let device: UInt64
    public let inode: UInt64
    public let backend: AutomationExecutableIdentity
    public let agent: AutomationExecutableIdentity
    /// Absent in legacy bare-helper sessions. The nested helper's own metadata
    /// is pinned separately from the containing application's identity.
    public let helperInfoSHA256: String?

    public init(appPath: String, version: String, build: String, sourceSHA256: String,
                device: UInt64, inode: UInt64, backend: AutomationExecutableIdentity,
                agent: AutomationExecutableIdentity, helperInfoSHA256: String? = nil) {
        self.appPath = appPath; self.version = version; self.build = build
        self.sourceSHA256 = sourceSHA256; self.device = device; self.inode = inode
        self.backend = backend; self.agent = agent; self.helperInfoSHA256 = helperInfoSHA256
    }
}

public struct AutomationExecutableIdentity: Codable, Equatable, Sendable {
    public let device: UInt64
    public let inode: UInt64
    public let sha256: String
}

public enum AutomationInstallation {
    public static let serviceLabel = "local.frank.phonto.manager.automation"
    public static let plistName = serviceLabel + ".plist"
    public static let agentBundleID = "local.frank.phonto.manager.automation"
    public static let helperAppPath = "Contents/Helpers/PhontoAutomationAgent.app"
    public static let agentPath = helperAppPath + "/Contents/MacOS/PhontoAutomationAgent"
    public static let legacyAgentPath = "Contents/Helpers/PhontoAutomationAgent"
    public static let backendPath = "Contents/Helpers/phonto"

    // A developer build, rollback or mounted image can be byte-for-byte
    // identical to the installation. Bundle identifiers alone cannot select
    // the owner of a BundleProgram registration.
    public static let installedPath = "/Applications/Phonto.app"

    static func ownsServices(appPath: String, bundleID: String?, executablePath: String?) -> Bool {
        appPath == installedPath && bundleID == UninstallFiles.bundleID &&
            executablePath == installedPath + "/Contents/MacOS/PhontoManager"
    }

    public static var isInstalledManager: Bool {
        ownsServices(appPath: Bundle.main.bundleURL.path, bundleID: Bundle.main.bundleIdentifier,
                     executablePath: try? AutomationProcessIdentity.current().executablePath)
    }

    public static func executablePath(forVersion version: String) -> String {
        version.compare("0.12.1", options: .numeric) == .orderedAscending ? legacyAgentPath : agentPath
    }

    /// launchd may keep BundleProgram's relative spelling in argv[0]. Resolve
    /// the running Mach-O image rather than interpreting argv[0] against CWD.
    public static func executingAgentAppURL() throws -> URL {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        guard size > 1 else { throw failure("Cannot locate the automation executable.") }
        var buffer = [CChar](repeating: 0, count: Int(size))
        let result = buffer.withUnsafeMutableBufferPointer { _NSGetExecutablePath($0.baseAddress, &size) }
        guard result == 0 else { throw failure("Cannot resolve the automation executable path.") }
        let path = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        let executable = URL(fileURLWithPath: path)
        try UninstallFiles.rejectSymlinks(executable)
        return try appURL(forAgentExecutable: executable.resolvingSymlinksInPath())
    }

    public static func appURL(forAgentExecutable executable: URL) throws -> URL {
        let path = executable.standardizedFileURL
        for relativePath in [agentPath, legacyAgentPath] where path.path.hasSuffix("/" + relativePath) {
            var app = path
            for _ in relativePath.split(separator: "/") { app.deleteLastPathComponent() }
            guard app.pathExtension == "app" else { continue }
            return app
        }
        throw failure("The automation executable must use a recognized layout inside Phonto.app/Contents/Helpers.")
    }

    /// Used only for explicit foreground authorization. Never substitute the
    /// enclosing manager's Bundle.main for the helper's location identity.
    public static func helperAppURL(in appURL: URL) throws -> URL {
        let identity = try inspectAppIdentity(appURL: appURL)
        guard identity.helperInfoSHA256 != nil else {
            throw failure("This installation does not contain the location authorization helper application.")
        }
        return URL(fileURLWithPath: identity.appPath).appendingPathComponent(helperAppPath)
    }

    public static func inspectAppIdentity(appURL: URL, verifySignature: Bool = true) throws -> AutomationAppIdentity {
        try UninstallFiles.rejectSymlinks(appURL)
        let app = appURL.resolvingSymlinksInPath()
        let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")), format: nil) as? [String: Any]
        guard info?["CFBundleIdentifier"] as? String == UninstallFiles.bundleID,
              info?["CFBundleExecutable"] as? String == "PhontoManager",
              let version = info?["CFBundleShortVersionString"] as? String,
              let build = info?["CFBundleVersion"] as? String else {
            throw failure("The automation service must run from a complete Phonto installation.")
        }
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: app.appendingPathComponent("Contents/Resources/BuildManifest.json"))) as? [String: Any]
        guard let source = manifest?["source_sha256"] as? String, source.count == 64,
              manifest?["app_version"] as? String == version,
              manifest?["app_build"] as? String == build else {
            throw failure("The automation installation has inconsistent build metadata.")
        }
        let nested = executablePath(forVersion: version) == agentPath
        let unexpected = app.appendingPathComponent(nested ? legacyAgentPath : helperAppPath)
        try UninstallFiles.rejectSymlinks(unexpected)
        guard try !UninstallFiles.entryExists(unexpected) else {
            throw failure("The automation installation contains an unexpected or ambiguous helper layout.")
        }
        var helperInfoSHA256: String?
        if nested {
            let helperInfoURL = app.appendingPathComponent(helperAppPath + "/Contents/Info.plist")
            try UninstallFiles.rejectSymlinks(helperInfoURL)
            let bytes = try Data(contentsOf: helperInfoURL)
            let helper = try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any]
            guard helper?["CFBundleIdentifier"] as? String == agentBundleID,
                  helper?["CFBundleExecutable"] as? String == "PhontoAutomationAgent",
                  helper?["CFBundlePackageType"] as? String == "APPL",
                  helper?["CFBundleShortVersionString"] as? String == version,
                  helper?["CFBundleVersion"] as? String == build,
                  helper?["LSUIElement"] as? Bool == true,
                  helper?["NSPrincipalClass"] as? String == "NSApplication",
                  !(helper?["NSLocationUsageDescription"] as? String ?? "").isEmpty,
                  !(helper?["NSLocationWhenInUseUsageDescription"] as? String ?? "").isEmpty else {
                throw failure("The automation helper application has inconsistent identity or location metadata.")
            }
            helperInfoSHA256 = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
        if verifySignature { try UninstallFiles.verifyCode(app) }
        var statValue = stat()
        guard lstat(app.path, &statValue) == 0, statValue.st_mode & S_IFMT == S_IFDIR else {
            throw failure("The automation installation disappeared during inspection.")
        }
        return try AutomationAppIdentity(appPath: app.path, version: version, build: build,
            sourceSHA256: source, device: UInt64(statValue.st_dev), inode: statValue.st_ino,
            backend: executableIdentity(app.appendingPathComponent(backendPath)),
            agent: executableIdentity(app.appendingPathComponent(executablePath(forVersion: version))),
            helperInfoSHA256: helperInfoSHA256)
    }

    public static func validate(_ identity: AutomationAppIdentity) throws {
        guard try inspectAppIdentity(appURL: URL(fileURLWithPath: identity.appPath), verifySignature: false) == identity else {
            throw failure("The installed application changed. Disable and re-enable automation from the current installation.")
        }
    }

    /// Used only during an explicit service stop, never during timer evaluation.
    /// Process inspection failures and malformed journals fail closed.
    public static func requireNoBackendWriters(stateRoot: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-x", "phonto"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        let rows = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        let verifiedReads = !rows.isEmpty && rows.allSatisfy { row in
            guard let pid = Int32(row), pid > 0 else { return false }
            return ReadOnlyChildren.shared.containsLiveProcess(pid)
        }
        guard process.terminationReason == .exit,
              (process.terminationStatus == 1 && rows.isEmpty) || (process.terminationStatus == 0 && verifiedReads) else {
            throw failure("A backend process is running or process inspection is unavailable; wait before disabling automation.")
        }
        let backups = stateRoot.appendingPathComponent("backups")
        try UninstallFiles.rejectSymlinks(backups)
        guard try UninstallFiles.entryExists(backups) else { return }
        let terminal: Set<String> = ["committed", "rolled_back", "restored", "aborted"]
        for directory in try FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil) {
            let journal = directory.appendingPathComponent("journal.json")
            try UninstallFiles.rejectSymlinks(journal)
            guard try UninstallFiles.entryExists(journal) else { continue }
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any]
            guard let phase = object?["phase"] as? String, terminal.contains(phase) else {
                throw failure("An unfinished or unrecognized backend transaction prevents background-service removal.")
            }
        }
    }

    private static func executableIdentity(_ url: URL) throws -> AutomationExecutableIdentity {
        try UninstallFiles.rejectSymlinks(url)
        var value = stat()
        guard lstat(url.path, &value) == 0, value.st_mode & S_IFMT == S_IFREG,
              FileManager.default.isExecutableFile(atPath: url.path) else {
            throw failure("An automation executable is missing or invalid.")
        }
        let hash = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        return AutomationExecutableIdentity(device: UInt64(value.st_dev), inode: value.st_ino, sha256: hash)
    }

    static func failure(_ message: String) -> BackendFailure {
        BackendFailure(code: "automation_blocked", message: message)
    }
}

public struct AutomationAgentSession: Codable, Equatable, Sendable {
    public let version: Int
    public let instanceID: UUID
    public let pid: Int32
    public let installation: AutomationAppIdentity
    /// Legacy sessions omit this field and remain valid stop/recovery evidence.
    /// New startup success requires this exact process birth and executable.
    public let process: AutomationProcessIdentity?

    public init(version: Int, instanceID: UUID, pid: Int32, installation: AutomationAppIdentity,
                process: AutomationProcessIdentity? = nil) {
        self.version = version; self.instanceID = instanceID; self.pid = pid
        self.installation = installation; self.process = process
    }
}

public struct AutomationStopRequest: Codable, Equatable, Sendable {
    public let version: Int
    public let requestID: UUID
    public let requestedAt: Date
}

public struct AutomationStopAcknowledgment: Codable, Equatable, Sendable {
    public let version: Int
    public let requestID: UUID
    public let session: AutomationAgentSession
    public let stoppedAt: Date
}

public enum AutomationManualPurpose: String, Codable, Sendable {
    case locationAuthorization, libraryMutation
}

public struct AutomationManualRequest: Codable, Equatable, Sendable {
    public static let currentVersion = 2
    public let version: Int
    public let requestID: UUID
    public let requestedAt: Date
    public let ownerPID: Int32
    public let ownerInstanceID: UUID
    public let purpose: AutomationManualPurpose
    public init(requestID: UUID = UUID(), requestedAt: Date = Date(), ownerPID: Int32,
                ownerInstanceID: UUID = UUID(), purpose: AutomationManualPurpose = .locationAuthorization) {
        version = Self.currentVersion; self.requestID = requestID; self.requestedAt = requestedAt
        self.ownerPID = ownerPID; self.ownerInstanceID = ownerInstanceID
        self.purpose = purpose
    }

    private enum CodingKeys: String, CodingKey {
        case version, requestID, requestedAt, ownerPID, ownerInstanceID, purpose
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let storedVersion = try values.decode(Int.self, forKey: .version)
        guard (1...Self.currentVersion).contains(storedVersion) else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: values,
                debugDescription: "Unsupported manual request version.")
        }
        version = Self.currentVersion
        requestID = try values.decode(UUID.self, forKey: .requestID)
        requestedAt = try values.decode(Date.self, forKey: .requestedAt)
        ownerPID = try values.decode(Int32.self, forKey: .ownerPID)
        ownerInstanceID = try values.decode(UUID.self, forKey: .ownerInstanceID)
        // The old barrier intentionally resumed future-only scheduling. Reading
        // its record preserves that policy without rewriting the owner's file.
        purpose = storedVersion == 1 ? .locationAuthorization : try values.decode(AutomationManualPurpose.self, forKey: .purpose)
    }
}

public struct AutomationManualCompletion: Codable, Equatable, Sendable {
    public let version: Int
    public let requestID: UUID
    public let completedAt: Date
}

private struct AutomationManualAcknowledgment: Codable, Equatable {
    let version: Int
    let requestID: UUID
    let session: AutomationAgentSession
    let acknowledgedAt: Date
}

/// The stop request is a persistent barrier. Every agent checks it before any
/// write, including after a restart. Only a successful, explicit enable clears it.
public struct AutomationControl: Sendable {
    public let rootURL: URL
    public init(rootURL: URL) { self.rootURL = rootURL }

    public func publishSession(identity: AutomationAppIdentity) throws -> AutomationAgentSession {
        let session = try makeSession(identity: identity)
        try publishSession(session)
        return session
    }

    public func makeSession(identity: AutomationAppIdentity) throws -> AutomationAgentSession {
        AutomationAgentSession(version: 1, instanceID: UUID(), pid: getpid(), installation: identity,
                               process: try AutomationProcessIdentity.current())
    }

    /// The runtime calls this only after initialization and event observers are
    /// ready. No runtime checkpoint is written by the manager to fake readiness.
    public func publishSession(_ session: AutomationAgentSession) throws {
        try write(session, name: "agent-session.json")
    }

    public func session() throws -> AutomationAgentSession? {
        let value: AutomationAgentSession? = try read("agent-session.json")
        guard value == nil || value?.version == 1 else { throw AutomationInstallation.failure("Unsupported automation session format.") }
        return value
    }

    /// Read-only startup/liveness evidence. A legacy PID-only receipt remains
    /// useful for safe stopping but cannot establish current helper readiness.
    public func verifiedRunningSession(expectedInstallation: AutomationAppIdentity,
                                       excludingInstanceID: UUID? = nil,
                                       inspectProcess: (Int32) throws -> AutomationProcessIdentity? = { try AutomationProcessIdentity.capture(pid: $0) }) throws -> AutomationAgentSession? {
        guard let value = try session(), value.instanceID != excludingInstanceID,
              value.installation == expectedInstallation, let process = value.process else { return nil }
        let executable = URL(fileURLWithPath: expectedInstallation.appPath)
            .appendingPathComponent(AutomationInstallation.executablePath(forVersion: expectedInstallation.version)).path
        guard process.pid == value.pid, process.userID == getuid(), process.executablePath == executable else {
            throw AutomationInstallation.failure("The background startup receipt has inconsistent process identity.")
        }
        guard try inspectProcess(value.pid) == process, try session() == value else { return nil }
        return value
    }

    public func requestStop() throws -> AutomationStopRequest {
        try AutomationStore(rootURL: rootURL).withRulesLease { try requestStopUnderRulesLease() }
    }

    func requestStopUnderRulesLease() throws -> AutomationStopRequest {
        let request = AutomationStopRequest(version: 1, requestID: UUID(), requestedAt: Date())
        try write(request, name: "control-stop.json")
        return request
    }

    func ensureStopRequest() throws -> AutomationStopRequest {
        try AutomationStore(rootURL: rootURL).withRulesLease {
            if let existing = try stopRequest() { return existing }
            return try requestStopUnderRulesLease()
        }
    }

    public func stopRequest() throws -> AutomationStopRequest? {
        let value: AutomationStopRequest? = try read("control-stop.json")
        guard value == nil || value?.version == 1 else { throw AutomationInstallation.failure("Unsupported automation stop request.") }
        return value
    }

    /// Call only after all started backend processes have exited and their true
    /// outcomes have been persisted. Remain idle while the barrier exists.
    public func acknowledgeStop(_ request: AutomationStopRequest, session: AutomationAgentSession) throws {
        guard try stopRequest()?.requestID == request.requestID else { return }
        try write(AutomationStopAcknowledgment(version: 1, requestID: request.requestID,
            session: session, stoppedAt: Date()), name: "control-stopped.json")
    }

    public func hasAcknowledgment(for request: AutomationStopRequest, installation: AutomationAppIdentity) throws -> Bool {
        guard let currentSession = try session(), currentSession.installation == installation else { return false }
        return try hasAcknowledgment(for: request, session: currentSession)
    }

    public func hasAcknowledgment(for request: AutomationStopRequest, session expectedSession: AutomationAgentSession) throws -> Bool {
        let ack: AutomationStopAcknowledgment? = try read("control-stopped.json")
        guard let ack, ack.version == 1, ack.requestID == request.requestID,
              ack.session == expectedSession, ack.stoppedAt >= request.requestedAt,
              try session() == expectedSession else { return false }
        return true
    }

    func prepareForEnableUnderRulesLease(expecting expected: AutomationStopRequest?) throws {
        guard try stopRequest() == expected else {
            throw AutomationInstallation.failure("The stop intent changed before background registration.")
        }
        for name in ["control-stopped.json", "control-stop.json"] {
            let url = rootURL.appendingPathComponent(name)
            try UninstallFiles.rejectSymlinks(url)
            if try UninstallFiles.entryExists(url) { try FileManager.default.removeItem(at: url) }
        }
    }

    public func recordServiceState(registered: Bool) throws {
        struct State: Codable { let version: Int; let registered: Bool; let updatedAt: Date }
        try write(State(version: 1, registered: registered, updatedAt: Date()), name: "service-state.json")
    }

    public func manualRequest() throws -> AutomationManualRequest? {
        let request: AutomationManualRequest? = try read("manual-request.json")
        guard request == nil || (request?.version == AutomationManualRequest.currentVersion && (request?.ownerPID ?? 0) > 1
            && request!.requestedAt.timeIntervalSince1970.isFinite) else {
            throw AutomationInstallation.failure("Invalid manual-selection request.")
        }
        return request
    }

    /// The gate creates its own manual lease in the same admission scope, so
    /// it must not recursively acquire rules.lock while publishing the request.
    func publishManualRequestUnderRulesLease(_ request: AutomationManualRequest) throws {
        try write(request, name: "manual-request.json")
    }

    public func manualCompletion(for request: AutomationManualRequest) throws -> AutomationManualCompletion? {
        let value: AutomationManualCompletion? = try read("manual-completed.json")
        guard let value else { return nil }
        guard value.version == 1, value.completedAt.timeIntervalSince1970.isFinite else {
            throw AutomationInstallation.failure("Invalid manual-selection completion.")
        }
        return value.requestID == request.requestID ? value : nil
    }

    public func acknowledgeManual(_ request: AutomationManualRequest, session: AutomationAgentSession) throws {
        guard try manualRequest() == request else { return }
        try write(AutomationManualAcknowledgment(version: 1, requestID: request.requestID,
            session: session, acknowledgedAt: Date()), name: "manual-ready.json")
    }

    public func manualReady(for request: AutomationManualRequest, session expected: AutomationAgentSession) throws -> Bool {
        let ready: AutomationManualAcknowledgment? = try read("manual-ready.json")
        guard ready?.version == 1, ready?.requestID == request.requestID, ready?.session == expected else { return false }
        return try session() == expected
    }

    public func completeManual(_ request: AutomationManualRequest, at completedAt: Date) throws {
        guard completedAt.timeIntervalSince1970.isFinite, try manualRequest() == request else {
            throw AutomationInstallation.failure("The manual-selection request changed before completion.")
        }
        try write(AutomationManualCompletion(version: 1, requestID: request.requestID,
            completedAt: completedAt), name: "manual-completed.json")
    }

    /// The lease and the process must both remain present. A stale request is a
    /// barrier requiring explicit review, never permission to resume old work.
    public func manualOwnerIsActive(for request: AutomationManualRequest) throws -> Bool {
        guard try manualRequest() == request else { return false }
        let path = rootURL.appendingPathComponent("manual.lock")
        try UninstallFiles.rejectSymlinks(path)
        let descriptor = open(path.path, O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0 {
            if errno == ENOENT { return false }
            throw AutomationInstallation.failure("Cannot inspect the manual-selection lease.")
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1 else {
            throw AutomationInstallation.failure("Invalid manual-selection lease.")
        }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return false }
        guard errno == EWOULDBLOCK || errno == EAGAIN else {
            throw AutomationInstallation.failure("Cannot determine the manual-selection lease state.")
        }
        if kill(request.ownerPID, 0) == 0 { return try manualRequest() == request }
        if errno == ESRCH { return false }
        throw AutomationInstallation.failure("Cannot inspect the manual-selection owner.")
    }

    public func recordedProcessIsAlive() throws -> Bool {
        guard let session = try session() else { return false }
        guard session.pid > 1 else { throw AutomationInstallation.failure("Invalid automation process identity.") }
        if let process = session.process {
            guard process.pid == session.pid else { throw AutomationInstallation.failure("The automation process identity is inconsistent.") }
            return try process.isRunning()
        }
        if kill(session.pid, 0) == 0 { return true }
        if errno == ESRCH { return false }
        throw AutomationInstallation.failure("Cannot inspect the automation process; refusing to change its registration.")
    }

    private func read<T: Decodable>(_ name: String) throws -> T? {
        let url = rootURL.appendingPathComponent(name)
        try UninstallFiles.rejectSymlinks(url)
        guard try UninstallFiles.entryExists(url) else { return nil }
        return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
    }

    private func write<T: Encodable>(_ value: T, name: String) throws {
        try UninstallFiles.rejectSymlinks(rootURL)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let url = rootURL.appendingPathComponent(name)
        try UninstallFiles.rejectSymlinks(url)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(value).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
