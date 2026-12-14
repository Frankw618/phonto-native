import AppKit
import Foundation
import PhontoCore

/// The editor may receive an owned transient fix separately from coordinate-free
/// diagnostics. The caller commits an explicit opt-in after the handoff drains.
struct AutomationHelperLocationEvidence: Equatable, Sendable {
    let authorization: AutomationLocationAuthorization
    let usableFix: Bool
    var cancelled = false
    var fix: AutomationLocationFix?
    var verificationFailure: BackendFailure?
}

struct AutomationLocationSetupOutcome {
    var evidence: AutomationHelperLocationEvidence?
    var cancelled = false
    var failure: BackendFailure?

    var succeeded: Bool {
        !cancelled && evidence?.cancelled != true && failure == nil && evidence?.authorization == .authorized && evidence?.usableFix == true
    }

    /// A temporary sampling failure does not revoke a completed permission grant.
    var canEnableAutomaticUpdates: Bool {
        !cancelled && evidence?.cancelled != true && failure == nil && evidence?.authorization == .authorized
    }
}

enum AutomationLocationSetupPhase { case idle, pausing, authorizing, finishing, resuming }

@MainActor
protocol AutomationLocationAuthorizationCoordinating: AnyObject {
    var phaseChanged: ((AutomationLocationSetupPhase) -> Void)? { get set }
    func authorize(expectedRevision: UInt64?) async -> AutomationLocationSetupOutcome
    func cancel()
}

extension AutomationLocationAuthorizationCoordinating {
    var phaseChanged: ((AutomationLocationSetupPhase) -> Void)? { get { nil } set {} }
}

/// A permission handoff owns the existing manual-selection barrier. The outer
/// operation keeps draining/restoring after cancellation; only the explicit
/// authorization child receives cancellation. Neither rules nor runtime are
/// written here, and an authorization probe is never registered.
@MainActor
final class AutomationLocationAuthorizationCoordinator: AutomationLocationAuthorizationCoordinating {
    var phaseChanged: ((AutomationLocationSetupPhase) -> Void)?
    private let readRules: () throws -> AutomationDocument?
    private let inspectIdentity: () throws -> AutomationAppIdentity
    private let readStop: () throws -> AutomationStopRequest?
    private let service: any AutomationServiceManaging
    private let manualSelection: any AutomationManualSelectionManaging
    private let authorizeHelper: () async throws -> AutomationHelperLocationEvidence
    private let cleanAuthorization: () async throws -> Void
    private let confirmAuthorizationIdle: () throws -> Void
    private let now: () -> Date
    private var running = false
    private(set) var cancellationRequested = false
    private var authorizationTask: Task<AutomationHelperLocationEvidence, Error>?
    private struct PendingCleanup {
        let saved: AutomationDocument?
        let identity: AutomationAppIdentity
        let restoreService: Bool
        let ownedStop: AutomationStopRequest?
    }
    // Only this coordinator can retry its own unfinished cleanup. This state
    // never authorizes cleanup of a retained request from another manager.
    private var pendingCleanup: PendingCleanup?

    init(storage: AutomationStore, appURL: URL,
         service: any AutomationServiceManaging,
         manualSelection: any AutomationManualSelectionManaging) {
        let probe = AutomationLocationProbeService(appURL: appURL)
        readRules = { try storage.loadRules() }
        inspectIdentity = { try AutomationInstallation.inspectAppIdentity(appURL: appURL) }
        readStop = { try AutomationControl(rootURL: storage.directory).stopRequest() }
        self.service = service
        self.manualSelection = manualSelection
        authorizeHelper = {
            guard let launchDate = NSRunningApplication.current.launchDate else {
                throw BackendFailure(code: "automation_blocked", message: "The manager has no verified launch identity.")
            }
            let result = try await probe.authorizeHelper(managerPID: ProcessInfo.processInfo.processIdentifier,
                                                        managerLaunchDate: launchDate)
            var evidence = AutomationHelperLocationEvidence(
                authorization: AutomationLocationAuthorization(rawValue: result.authorization) ?? .unavailable,
                usableFix: result.usableFix,
                cancelled: result.reason == "authorization_cancelled")
            if result.usableFix {
                do {
                    evidence.fix = try probe.readOwnedAuthorizationFix()
                    if evidence.fix == nil {
                        evidence.verificationFailure = BackendFailure(code: "automation_blocked",
                            message: "The helper's current location could not be verified. Retry location setup.")
                    }
                }
                catch {
                    evidence.verificationFailure = error as? BackendFailure
                        ?? BackendFailure(code: "automation_blocked", message: error.localizedDescription)
                }
            }
            return evidence
        }
        cleanAuthorization = { try await probe.cleanupOwnedAuthorization() }
        confirmAuthorizationIdle = {
            guard (probe.status == .notRegistered || probe.status == .notFound),
                  try !probe.hasRetainedState() else {
                throw BackendFailure(code: "automation_blocked", message: "Finish the retained location request before resuming automatic switching.")
            }
        }
        now = Date.init
    }

    /// Every OS/state boundary is injected for isolated lifecycle tests.
    init(readRules: @escaping () throws -> AutomationDocument?,
         inspectIdentity: @escaping () throws -> AutomationAppIdentity,
         readStop: @escaping () throws -> AutomationStopRequest?,
         service: any AutomationServiceManaging,
         manualSelection: any AutomationManualSelectionManaging,
         authorizeHelper: @escaping () async throws -> AutomationHelperLocationEvidence,
         cleanAuthorization: @escaping () async throws -> Void,
         confirmAuthorizationIdle: @escaping () throws -> Void,
         now: @escaping () -> Date = Date.init) {
        self.readRules = readRules; self.inspectIdentity = inspectIdentity
        self.readStop = readStop
        self.service = service; self.manualSelection = manualSelection
        self.authorizeHelper = authorizeHelper; self.cleanAuthorization = cleanAuthorization
        self.confirmAuthorizationIdle = confirmAuthorizationIdle; self.now = now
    }

    func authorize(expectedRevision: UInt64?) async -> AutomationLocationSetupOutcome {
        guard !running else {
            return AutomationLocationSetupOutcome(failure: failure("Another location setup is still finishing."))
        }
        running = true; cancellationRequested = false
        // The caller may cancel its wait, but cannot interrupt a started drain.
        let operation = Task { @MainActor in await perform(expectedRevision: expectedRevision) }
        let outcome = await withTaskCancellationHandler {
            await operation.value
        } onCancel: {
            Task { @MainActor in self.cancel() }
        }
        running = false; authorizationTask = nil
        return outcome
    }

    func cancel() {
        guard running else { return }
        cancellationRequested = true
        authorizationTask?.cancel()
    }

    private func perform(expectedRevision: UInt64?) async -> AutomationLocationSetupOutcome {
        var outcome = AutomationLocationSetupOutcome()
        var request: AutomationManualRequest?
        defer {
            if request != nil { manualSelection.abandon() }
            phaseChanged?(.idle)
        }
        do {
            let pending = pendingCleanup
            let saved: AutomationDocument?
            let identity: AutomationAppIdentity
            if let pending {
                saved = pending.saved; identity = pending.identity
            } else {
                saved = try readRules(); identity = try inspectIdentity()
            }
            guard saved?.revision == expectedRevision else { throw AutomationStoreError.revisionConflict }
            try validate(saved, identity: identity)
            let originalStatus = service.status
            guard originalStatus != .unknown && originalStatus != .requiresApproval else {
                throw failure("Review or disable the background service in System Settings before allowing location.")
            }
            let originalStop = try readStop()
            if let pending {
                try validateStop(pending.ownedStop)
                guard originalStatus == .notRegistered || originalStatus == .notFound else {
                    throw failure("The background registration changed while location cleanup was pending.")
                }
            }
            let restoreService = pending?.restoreService
                ?? (saved?.globalEnabled == true && originalStatus == .enabled && originalStop == nil)
            var ownedStop = originalStop
            if pending == nil { try confirmAuthorizationIdle() }
            if cancellationRequested { outcome.cancelled = true; return outcome }

            phaseChanged?(.pausing)
            let ownedRequest = try await manualSelection.begin(purpose: .locationAuthorization, timeout: .seconds(30))
            request = ownedRequest
            try validate(saved, identity: identity)
            try validateStop(originalStop)
            guard service.status == originalStatus else {
                throw failure("The background registration changed before location setup could stop it.")
            }
            if service.status != .notRegistered && service.status != .notFound {
                // The service returns the exact request it issued. A newer
                // request may arrive while unregistering or before this task
                // resumes; observing it must never transfer stop ownership.
                guard let issuedStop = try await service.stopAndUnregister(timeout: .seconds(30)) else {
                    throw failure("The background service did not return a verified stop request. Automatic switching remains paused.")
                }
                ownedStop = issuedStop
            }
            try validate(saved, identity: identity)
            try validateStop(ownedStop)
            guard service.status == .notRegistered || service.status == .notFound else {
                throw failure("The previous background service has not finished stopping.")
            }

            if pending != nil {
                phaseChanged?(.finishing)
                try await cleanAuthorization()
                pendingCleanup = nil
                try validate(saved, identity: identity)
                try validateStop(ownedStop)
                try confirmAuthorizationIdle()
                guard service.status == .notRegistered || service.status == .notFound else {
                    throw failure("The background registration changed while location cleanup was finishing.")
                }
            }

            if !cancellationRequested {
                phaseChanged?(.authorizing)
                let authorization = Task { @MainActor in try await authorizeHelper() }
                authorizationTask = authorization
                do {
                    outcome.evidence = try await authorization.value
                    outcome.failure = outcome.evidence?.verificationFailure
                    outcome.cancelled = outcome.evidence?.cancelled == true || cancellationRequested
                } catch is CancellationError {
                    outcome.cancelled = true
                } catch {
                    outcome.failure = asFailure(error)
                }
                authorizationTask = nil
            } else { outcome.cancelled = true }

            // This method removes only the request published by this service
            // instance. An earlier or competing request remains a blocker.
            phaseChanged?(.finishing)
            do { try await cleanAuthorization() }
            catch {
                pendingCleanup = PendingCleanup(saved: saved, identity: identity,
                    restoreService: restoreService, ownedStop: ownedStop)
                outcome.failure = combining(outcome.failure, error, context: "Location setup could not finish cleanup")
                outcome.cancelled = outcome.cancelled || cancellationRequested
                return outcome
            }
            try validate(saved, identity: identity)
            try validateStop(ownedStop)
            try confirmAuthorizationIdle()
            guard service.status == .notRegistered || service.status == .notFound else {
                throw failure("The background registration changed during location setup.")
            }

            if restoreService {
                phaseChanged?(.resuming)
                var verifiedInitialStop = false
                do {
                    try await service.enable(validating: { [self] in
                        try validate(saved, identity: identity)
                        // Bind the core's initial stop snapshot to this handoff.
                        // The core then owns and validates its internal recovery
                        // stop transitions, including its rebind stop request.
                        if !verifiedInitialStop {
                            try validateStop(ownedStop)
                            verifiedInitialStop = true
                        }
                        try confirmAuthorizationIdle()
                    })
                } catch {
                    outcome.failure = combining(outcome.failure, error, context: "Automatic switching could not resume")
                    outcome.cancelled = outcome.cancelled || cancellationRequested
                    return outcome
                }
            }
            // Keep the agent paused even while its startup recovery runs. A
            // ready session does not require scheduling to be unblocked. Only
            // the final completion time becomes the future-only baseline.
            try validate(saved, identity: identity)
            try validateStop(restoreService ? nil : ownedStop)
            try manualSelection.complete(ownedRequest, at: now())
            request = nil
        } catch {
            let context = request == nil ? "Location setup could not start" : "Automatic switching remains paused"
            outcome.failure = combining(outcome.failure, error, context: context)
        }
        outcome.cancelled = outcome.cancelled || cancellationRequested
        return outcome
    }

    private func validate(_ saved: AutomationDocument?, identity: AutomationAppIdentity) throws {
        guard try readRules() == saved else { throw AutomationStoreError.revisionConflict }
        guard try inspectIdentity() == identity else {
            throw failure("The installation changed during location setup. Automatic switching remains paused.")
        }
    }

    private func validateStop(_ expected: AutomationStopRequest?) throws {
        let current = try readStop()
        guard current == expected else {
            throw failure("A newer stop request interrupted location setup. Automatic switching remains paused.")
        }
    }

    private func combining(_ original: BackendFailure?, _ error: Error, context: String) -> BackendFailure {
        let next = asFailure(error)
        guard let original else { return failure(context + ": " + next.message) }
        return BackendFailure(code: original.code, message: original.message + "\n" + context + ": " + next.message,
            backupID: original.backupID, detail: original.detail, diagnostics: original.diagnostics,
            detailKey: original.detailKey, detailArguments: original.detailArguments)
    }

    private func failure(_ message: String) -> BackendFailure {
        BackendFailure(code: "automation_blocked", message: message)
    }

    private func asFailure(_ error: Error) -> BackendFailure {
        error as? BackendFailure ?? failure(error.localizedDescription)
    }
}
