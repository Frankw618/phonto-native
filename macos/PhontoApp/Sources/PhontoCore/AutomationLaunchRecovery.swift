import Darwin
import Foundation

/// Registration and execution are separate facts. These phases describe only
/// an explicit startup attempt, never location permission or wallpaper playback.
public enum AutomationLaunchPhase: String, Sendable {
    case idle, starting, recovering, running, failed
}

public struct AutomationLaunchRecoveryPolicy: Sendable {
    public var initialWait: Duration
    public var repairWait: Duration
    public var reboundWait: Duration
    public var pollInterval: Duration

    public init(initialWait: Duration = .seconds(5), repairWait: Duration = .seconds(12),
                reboundWait: Duration = .seconds(8), pollInterval: Duration = .milliseconds(100)) {
        self.initialWait = initialWait; self.repairWait = repairWait
        self.reboundWait = reboundWait; self.pollInterval = pollInterval
    }
}

/// A bounded recovery policy shared by the real service and the isolated probe.
/// The owner supplies the proof of entry and its own safe stop/drain discipline.
/// No job dictionaries, system logs, or private BTM records are interpreted here.
@MainActor
public struct AutomationLaunchRecovery {
    private let policy: AutomationLaunchRecoveryPolicy
    private let now: () -> Duration
    private let sleep: (Duration) async throws -> Void

    public init(policy: AutomationLaunchRecoveryPolicy = .init(),
                now: @escaping () -> Duration = { .nanoseconds(Int64(clamping: DispatchTime.now().uptimeNanoseconds)) },
                sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.policy = policy; self.now = now; self.sleep = sleep
    }

    public func ensureStarted(status: () -> AutomationServiceStatus,
                              validate: () throws -> Void,
                              isReady: () throws -> Bool,
                              validateReady: (() async throws -> Void)? = nil,
                              requestStart: () async throws -> Void,
                              rebind: () async throws -> Void,
                              phaseChanged: (AutomationLaunchPhase) -> Void = { _ in }) async throws {
        guard policy.initialWait >= .zero, policy.repairWait >= .zero,
              policy.reboundWait >= .zero, policy.pollInterval > .zero else {
            throw AutomationInstallation.failure("Invalid background startup recovery limits.")
        }
        func check() throws {
            try Task.checkCancellation()
            try validate()
            guard status() == .enabled else {
                throw AutomationInstallation.failure("The background service is not enabled. Review background permission before retrying.")
            }
        }
        func ready() async throws -> Bool {
            try check()
            let value = try isReady()
            try check()
            if value, let validateReady {
                // Expensive signature/content verification is asynchronous.
                // Recheck both intent and the actual process after it returns.
                try await validateReady()
                try check()
                guard try isReady() else { try check(); return false }
                try check()
            }
            return value
        }
        func wait(_ duration: Duration) async throws -> Bool {
            let deadline = now() + duration
            while true {
                if try await ready() { return true }
                let remaining = deadline - now()
                guard remaining > .zero else { return false }
                try await sleep(min(policy.pollInterval, remaining))
            }
        }
        do {
            phaseChanged(.starting)
            if try await wait(policy.initialWait) { phaseChanged(.running); return }
            phaseChanged(.recovering)
            try check()
            if try await ready() { phaseChanged(.running); return }
            var terminalRequestFailure: AutomationLaunchRequestFailure?
            do { try await requestStart() }
            catch let failure as AutomationLaunchRequestFailure {
                // A confirmed finished client can have prompted the system's
                // repair even if that particular start failed. Preserve its
                // outcome, then use the same guarded wait/rebind budget. No
                // other error (including cancellation or a live client) qualifies.
                terminalRequestFailure = failure
            }
            if try await wait(policy.repairWait) { phaseChanged(.running); return }
            try check()
            if try await ready() { phaseChanged(.running); return }
            try await rebind()
            if try await wait(policy.reboundWait) { phaseChanged(.running); return }
            let detail = terminalRequestFailure.map { " Start request detail: \($0.localizedDescription)" } ?? ""
            throw AutomationInstallation.failure("The background helper did not confirm startup after one scoped recovery. Disable automation and retry from the current installation." + detail)
        } catch {
            phaseChanged(.failed)
            throw error
        }
    }

    /// Public launchctl requests one run of an existing SMAppService job. There
    /// is deliberately no -k, bootstrap, program override, or database reset.
    public static func requestStart(serviceLabel: String) async throws {
        try await requestStart(serviceLabel: serviceLabel, client: SystemAutomationLaunchClient())
    }

    static func requestStart(serviceLabel: String, client: any AutomationLaunchClient,
                             timeout: Duration = .seconds(5), terminationGrace: Duration = .seconds(1),
                             now: @escaping () -> Duration = { .nanoseconds(Int64(clamping: DispatchTime.now().uptimeNanoseconds)) },
                             sleep: @escaping (Duration) async throws -> Void = { duration in
                                 // A cancelled caller still drains its short start client.
                                 await Task.detached { try? await Task.sleep(for: duration) }.value
                             }) async throws {
        guard [AutomationInstallation.serviceLabel, AutomationLocationProbeService.serviceLabel].contains(serviceLabel),
              timeout > .zero, terminationGrace >= .zero else {
            throw AutomationInstallation.failure("Only Phonto's registered background jobs may be restarted.")
        }
        try Task.checkCancellation()
        try client.start(arguments: ["kickstart", "gui/\(getuid())/\(serviceLabel)"])
        let deadline = now() + timeout
        while client.isRunning, now() < deadline {
            let remaining = deadline - now()
            if remaining > .zero { try await sleep(min(.milliseconds(50), remaining)) }
        }
        if client.isRunning {
            // This is only the exact /bin/launchctl client this call created,
            // never the helper, backend, or a process found by name. Its outcome
            // remains uncertain; the owner retains a stop/cleanup barrier.
            client.requestTermination()
            let grace = now() + terminationGrace
            while client.isRunning, now() < grace {
                let remaining = grace - now()
                if remaining > .zero { try await sleep(min(.milliseconds(50), remaining)) }
            }
            try Task.checkCancellation()
            guard !client.isRunning else {
                throw AutomationInstallation.failure("The scoped background start client did not exit after its time limit. Its outcome is uncertain; no further launch recovery was attempted.")
            }
            throw AutomationLaunchRequestFailure.timedOutAfterExit(status: client.terminationStatus)
        }
        try Task.checkCancellation()
        guard client.terminationStatus == 0 else {
            throw AutomationLaunchRequestFailure.exitedUnsuccessfully(status: client.terminationStatus)
        }
    }

}

/// Constructed only after the owned start client is known to have exited.
/// It authorizes continuing an already bounded recovery attempt, not reporting
/// helper success. Cancellation, spawn errors and live/unknown clients stay fatal.
enum AutomationLaunchRequestFailure: Error, LocalizedError, Sendable {
    case exitedUnsuccessfully(status: Int32)
    case timedOutAfterExit(status: Int32)

    var errorDescription: String? {
        switch self {
        case .exitedUnsuccessfully(let status):
            "The scoped background start client finished unsuccessfully (status \(status))."
        case .timedOutAfterExit(let status):
            "The scoped background start request exceeded its time limit; its launchctl client exited (status \(status))."
        }
    }
}

/// Only the short-lived launchctl client implements this boundary. Tests inject
/// a fake client, so timeout/cancellation fixtures never signal a real process.
@MainActor
protocol AutomationLaunchClient: AnyObject {
    var isRunning: Bool { get }
    var terminationStatus: Int32 { get }
    func start(arguments: [String]) throws
    func requestTermination()
}

@MainActor
private final class SystemAutomationLaunchClient: AutomationLaunchClient {
    private let process = Process()
    var isRunning: Bool { process.isRunning }
    var terminationStatus: Int32 { process.terminationStatus }
    func start(arguments: [String]) throws {
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        // Observe the exact client's eventual exit even after its grace period.
        process.terminationHandler = { _ in }
        try process.run()
    }
    func requestTermination() { if process.isRunning { process.terminate() } }
}

/// PID existence alone cannot prove that a startup receipt belongs to this
/// process. The public process APIs also pin its birth time, user and executable.
public struct AutomationProcessIdentity: Codable, Equatable, Sendable {
    public let pid: Int32
    public let userID: UInt32
    public let startSeconds: UInt64
    public let startMicroseconds: UInt64
    public let executablePath: String

    public init(pid: Int32, userID: UInt32, startSeconds: UInt64,
                startMicroseconds: UInt64, executablePath: String) {
        self.pid = pid; self.userID = userID; self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds; self.executablePath = executablePath
    }

    public static func current() throws -> Self {
        guard let value = try capture(pid: getpid()) else {
            throw AutomationInstallation.failure("Cannot identify the current background process.")
        }
        return value
    }

    public static func capture(pid: Int32) throws -> Self? {
        guard pid > 1 else { throw AutomationInstallation.failure("Invalid background process identifier.") }
        func inspect() throws -> proc_bsdinfo? {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            let count = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
            if count == 0 && errno == ESRCH { return nil }
            guard count == size, info.pbi_pid == UInt32(pid) else {
                throw AutomationInstallation.failure("Cannot verify the background process identity.")
            }
            if info.pbi_status == SZOMB { return nil }
            return info
        }
        guard let before = try inspect() else { return nil }
        // PROC_PIDPATHINFO_MAXSIZE is an expression macro Swift does not import.
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &path, UInt32(path.count))
        if length <= 0, try inspect() == nil { return nil }
        guard length > 0 else { throw AutomationInstallation.failure("Cannot identify the background executable.") }
        guard let after = try inspect() else { return nil }
        guard before.pbi_uid == after.pbi_uid,
              before.pbi_start_tvsec == after.pbi_start_tvsec,
              before.pbi_start_tvusec == after.pbi_start_tvusec else {
            throw AutomationInstallation.failure("The background process changed during inspection.")
        }
        let executable = path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        guard executable.hasPrefix("/") else { throw AutomationInstallation.failure("The background executable path is invalid.") }
        return Self(pid: pid, userID: after.pbi_uid, startSeconds: after.pbi_start_tvsec,
                    startMicroseconds: after.pbi_start_tvusec,
                    executablePath: URL(fileURLWithPath: executable).resolvingSymlinksInPath().path)
    }

    public func isRunning() throws -> Bool {
        guard pid > 1, userID == getuid(), startSeconds > 0,
              startMicroseconds < 1_000_000, executablePath.hasPrefix("/") else {
            throw AutomationInstallation.failure("The saved background process identity is invalid.")
        }
        return try Self.capture(pid: pid) == self
    }
}
