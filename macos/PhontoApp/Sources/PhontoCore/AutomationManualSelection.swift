import Darwin
import Foundation

@MainActor
public protocol AutomationManualSelectionManaging: AnyObject {
    func begin(purpose: AutomationManualPurpose, timeout: Duration) async throws -> AutomationManualRequest
    func complete(_ request: AutomationManualRequest, at completedAt: Date) throws
    func abandon()
}

/// Explicit foreground operations own this independent barrier. Completion is allowed only
/// after the caller's BackendClient has drained the started write naturally.
@MainActor
public final class AutomationManualSelectionGate: AutomationManualSelectionManaging {
    public let control: AutomationControl
    private let confirmNoWriters: () throws -> Void
    private var lease: Int32 = -1
    private var owned: AutomationManualRequest?

    public init(rootURL: URL, confirmNoWriters: (() throws -> Void)? = nil) {
        control = AutomationControl(rootURL: rootURL)
        self.confirmNoWriters = confirmNoWriters ?? {
            try AutomationInstallation.requireNoBackendWriters(stateRoot: rootURL.deletingLastPathComponent())
        }
    }

    deinit { if lease >= 0 { releaseAutomationManualLease(lease) } }

    public func begin(purpose: AutomationManualPurpose, timeout: Duration = .seconds(30)) async throws -> AutomationManualRequest {
        guard lease < 0 else { throw AutomationInstallation.failure("Another manual selection is still pending.") }
        do {
            let storage = AutomationStore(rootURL: control.rootURL)
            let (request, expectedSession) = try storage.withNewWorkAdmission {
                try UninstallFiles.rejectSymlinks(control.rootURL)
                let path = control.rootURL.appendingPathComponent("manual.lock")
                try UninstallFiles.rejectSymlinks(path)
                let descriptor = open(path.path, O_CREAT | O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard descriptor >= 0 else { throw AutomationInstallation.failure("Cannot open the manual-selection lease.") }
                var info = stat()
                guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                      info.st_uid == getuid(), info.st_nlink == 1, flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                    close(descriptor)
                    throw AutomationInstallation.failure("A manual selection is active or its lease cannot be verified.")
                }
                lease = descriptor
                if let previous = try control.manualRequest(), try control.manualCompletion(for: previous) == nil {
                    // The old GUI may have exited while a backend continued writing.
                    try confirmNoWriters()
                }
                let request = AutomationManualRequest(ownerPID: getpid(), purpose: purpose)
                try control.publishManualRequestUnderRulesLease(request)
                owned = request
                return (request, try control.session())
            }
            // Keep only manual.lock while waiting. The agent must be able to
            // acquire its rules/runtime leases to drain and acknowledge us.
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            while true {
                guard try control.manualRequest() == request, try control.session() == expectedSession else {
                    throw AutomationInstallation.failure("The automation session changed during manual selection. Retry after reviewing its state.")
                }
                if let expectedSession, try control.manualReady(for: request, session: expectedSession) { break }
                if let expectedSession, let stop = try control.stopRequest(),
                   try control.hasAcknowledgment(for: stop, session: expectedSession) {
                    try confirmNoWriters(); break
                }
                if try !control.recordedProcessIsAlive() { try confirmNoWriters(); break }
                guard clock.now < deadline else {
                    throw AutomationInstallation.failure("Automation has not finished its current write. Manual selection was not started; review and retry.")
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard try control.manualRequest() == request, try control.session() == expectedSession else {
                throw AutomationInstallation.failure("The automation session changed before manual selection could start.")
            }
            return request
        } catch {
            abandon()
            throw error
        }
    }

    public func complete(_ request: AutomationManualRequest, at completedAt: Date = Date()) throws {
        guard lease >= 0, owned == request else {
            throw AutomationInstallation.failure("This process no longer owns the manual-selection barrier.")
        }
        try control.completeManual(request, at: completedAt)
        abandon()
    }

    /// Never deletes the persisted request or guesses whether a writer finished.
    public func abandon() {
        owned = nil
        if lease >= 0 { releaseAutomationManualLease(lease); lease = -1 }
    }
}

/// A forked child may temporarily retain the same open-file description even
/// with CLOEXEC. Explicitly release our successful flock before closing it.
func releaseAutomationManualLease(_ descriptor: Int32) {
    _ = flock(descriptor, LOCK_UN)
    close(descriptor)
}
