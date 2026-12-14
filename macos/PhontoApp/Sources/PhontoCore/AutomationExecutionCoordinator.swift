import Foundation

public enum AutomationEvaluationReason: Sendable, Hashable {
    case start, configuration, appearance, clock, wake, timer, sleep, location
}

/// Serializes event evaluation and backend writes without depending on AppKit,
/// launchd, real location, or the production state directory. All changing system
/// observations and installation checks are injected by the agent shell.
@MainActor
public final class AutomationExecutionCoordinator {
    public private(set) var checkpoint: AutomationRuntime
    public private(set) var document: AutomationDocument?
    public private(set) var isProcessing = false
    public private(set) var acknowledgedStop: UUID?
    public private(set) var exitRequested = false
    public var reschedule: ((TimeInterval) -> Void)?
    public var reportError: ((String) -> Void)?
    /// Called once, after processing has returned and disabled/stop authority
    /// plus writer absence have been checked again. The shell exits normally.
    public var requestExit: (() -> Void)?
    /// The agent shell requests one native fix or cancels its current request.
    /// Permission prompts belong only to an explicit GUI action.
    public var locationRequestHandler: ((Bool) -> Void)?

    private let storage: AutomationStore
    private let control: AutomationControl
    private let session: AutomationAgentSession
    private let backend: any WallpaperBackend
    private let validateInstallation: () throws -> Void
    private let confirmNoWriters: () throws -> Void
    private let now: () -> Date
    private let appearance: () -> AutomationAppearance
    private let timeZone: () -> TimeZone
    private var checkpointRevision: UInt64?
    private var reasons: Set<AutomationEvaluationReason> = []
    private var processingTask: Task<Void, Never>?
    private var exitTask: Task<Void, Never>?
    private var exitAfterDrain = false
    private var stopBarrierSeen = false
    private var loadedBaseline = false
    private var observedAppearanceInSession = false
    private var stateFailure = false
    private var pendingLocationUpdate: AutomationLocationUpdate?
    private var locationRequestActive = false
    private var acknowledgedManual: UUID?
    private var manualBarrierActive = false

    public func updateLocation(_ update: AutomationLocationUpdate) {
        pendingLocationUpdate = update
        notify(.location)
    }

    public init(storage: AutomationStore, control: AutomationControl, session: AutomationAgentSession,
                backend: any WallpaperBackend, validateInstallation: @escaping () throws -> Void,
                confirmNoWriters: @escaping () throws -> Void = {},
                now: @escaping () -> Date = Date.init,
                appearance: @escaping () -> AutomationAppearance,
                timeZone: @escaping () -> TimeZone = { .current }) throws {
        self.storage = storage
        self.control = control
        self.session = session
        self.backend = backend
        self.validateInstallation = validateInstallation
        self.confirmNoWriters = confirmNoWriters
        self.now = now
        self.appearance = appearance
        self.timeZone = timeZone
        let saved = try storage.loadRuntime()
        checkpoint = saved ?? AutomationRuntime()
        checkpointRevision = saved?.revision
    }

    public func notify(_ reason: AutomationEvaluationReason) {
        guard !exitRequested else { return }
        reasons.insert(reason)
        guard !isProcessing else { return }
        isProcessing = true
        processingTask = Task { [weak self] in
            guard let self else { return }
            while !self.reasons.isEmpty {
                let current = self.reasons
                self.reasons.removeAll()
                let shouldReschedule = await self.evaluate(current)
                if shouldReschedule { self.reschedule?(self.nextCheckInterval()) }
            }
            self.isProcessing = false
            if self.exitAfterDrain { self.scheduleExitAfterDrain() }
        }
    }

    /// A testing/drain observation only. Cancellation never cancels the writer task.
    public func waitUntilIdle() async {
        repeat {
            await processingTask?.value
            await exitTask?.value
        } while isProcessing || exitTask != nil
    }

    private func scheduleExitAfterDrain() {
        guard exitTask == nil, !exitRequested else { return }
        let drain = processingTask
        exitTask = Task { [weak self] in
            await drain?.value
            guard let self else { return }
            self.exitTask = nil
            guard !self.isProcessing else { return }
            do {
                if let stop = try self.control.stopRequest() {
                    guard self.acknowledgedStop == stop.requestID,
                          try self.control.hasAcknowledgment(for: stop, session: self.session) else {
                        self.acknowledgedStop = nil
                        self.notify(.configuration)
                        return
                    }
                } else if try self.storage.loadRules()?.globalEnabled == true {
                    // An enable saved while the previous work drained revokes
                    // a disabled-only exit; no old snapshot may end that run.
                    self.exitAfterDrain = false
                    self.notify(.configuration)
                    return
                }
                try self.confirmNoWriters()
                self.clearFailure()
                try self.persistIfChanged()
                // Process inspection may take time. Recheck the final authority
                // under the same lease used by enables and stop publication,
                // then request normal exit before releasing that boundary.
                let committedExit = try self.storage.withRulesLease {
                    if let stop = try self.control.stopRequest() {
                        guard self.acknowledgedStop == stop.requestID,
                              try self.control.hasAcknowledgment(for: stop, session: self.session) else {
                            self.acknowledgedStop = nil
                            return false
                        }
                    } else if try self.storage.loadRules()?.globalEnabled == true {
                        self.exitAfterDrain = false
                        return false
                    }
                    self.exitRequested = true
                    self.requestExit?()
                    return true
                }
                if !committedExit { self.notify(.configuration) }
            } catch {
                // A blocked exit is not a configuration-read recovery signal.
                // Keeping those separate avoids a write/clear/error loop from
                // the filesystem notifications of our own failure checkpoint.
                self.recordFailure(error)
                self.reschedule?(60)
            }
        }
    }

    /// A heartbeat remains active even when switching is disabled or a stop was
    /// acknowledged, so a missing/coalesced file watcher cannot block shutdown.
    public func nextCheckInterval() -> TimeInterval {
        guard !stopBarrierSeen, !stateFailure, !manualBarrierActive,
              checkpoint.resourceRecovery?.phase != .paused,
              let document, document.globalEnabled else { return 60 }
        let instant = now()
        let evaluatedThrough = min(checkpoint.lastCheckedAt ?? instant, instant)
        let next = AutomationScheduler(timeZone: timeZone()).nextOccurrence(document: document,
            after: evaluatedThrough, locationState: checkpoint.locationState,
            consumedSolarIDs: Set(checkpoint.consumedSolarIDs))?.scheduledAt
        let waitingForWriter = checkpoint.alignment?.requestID == document.alignmentRequest?.id
            && checkpoint.alignment?.phase == .waiting && checkpoint.alignment?.waitingReason == .busy
        let limit: TimeInterval = checkpoint.deferredOccurrence == nil && !waitingForWriter ? 60 : 5
        return min(limit, max(0.05, next?.timeIntervalSince(instant) ?? limit))
    }

    private func evaluate(_ reasons: Set<AutomationEvaluationReason>) async -> Bool {
        do {
            // Recovery is independent of the rule set. A stop acknowledgment
            // must not hide an interrupted writer's unknown terminal outcome.
            if !loadedBaseline {
                loadedBaseline = true
                if let pending = checkpoint.pendingOccurrence {
                    if checkpoint.resourceRecovery?.phase == .repairing {
                        checkpoint.resourceRecovery?.phase = .paused
                        checkpoint.resourceRecovery?.updatedAt = now()
                        checkpoint.resourceRecovery?.message = "Automatic switching is paused because the previous process ended before resource restoration was confirmed. Inspect the wallpaper and explicitly resume automatic switching."
                    }
                    checkpoint.record(AutomationExecutionResult(occurrence: pending, outcome: .uncertain,
                        completedAt: now(), message: "The previous process ended before recording the operation result. Inspect the library before applying this rule again."))
                    checkpoint.lastCheckedAt = max(checkpoint.lastCheckedAt ?? pending.scheduledAt, pending.scheduledAt)
                    try persist()
                }
            }
            if let request = try control.stopRequest() {
                stopBarrierSeen = true
                cancelLocationRequest()
                if acknowledgedStop != request.requestID {
                    if checkpoint.recentResults.contains(where: { $0.outcome == .uncertain }) {
                        // A previous process may have left an orphaned backend.
                        // Never claim it drained merely because this instance is idle.
                        try confirmNoWriters()
                    }
                    checkpoint.deferredOccurrence = nil
                    clearFailure()
                    try persistIfChanged()
                    try control.acknowledgeStop(request, session: session)
                    acknowledgedStop = request.requestID
                    stateFailure = false
                    exitAfterDrain = true
                    return true
                }
                return reasons != [.configuration]
            }
            guard !stopBarrierSeen else { return reasons != [.configuration] }
            if try handleManualBarrier() { return true }

            let latest = try storage.loadRules()
            let changed = latest != document
            let autoModeChanged = document != nil && latest?.autoUpdateLocation != document?.autoUpdateLocation
            let switchedPreset = document != nil && (latest?.activePresetID != document?.activePresetID
                || latest?.activatedAt != document?.activatedAt)
            // Ignore the directory events caused by our own atomic checkpoint
            // writes, including Busy checkpoints. They must not retry immediately
            // or postpone an existing timer. A coalesced timer/wake is retained.
            if reasons == [.configuration], !changed, !stateFailure { return false }
            let recoveredState = stateFailure
            stateFailure = false
            document = latest
            if autoModeChanged {
                cancelLocationRequest()
                if latest?.autoUpdateLocation == true {
                    checkpoint.locationState.lastAttemptAt = nil
                    checkpoint.locationState.failureMessage = nil
                    checkpoint.locationState.status = .idle
                }
            }
            if switchedPreset {
                // A preset change is configuration, not an observed appearance
                // transition. Its fresh baseline also invalidates deferred work.
                observedAppearanceInSession = false
                checkpoint.deferredOccurrence = nil
            }
            if recoveredState { clearFailure() }
            guard let latest, latest.globalEnabled else {
                cancelLocationRequest()
                pendingLocationUpdate = nil
                checkpoint.deferredOccurrence = nil
                try persistIfChanged()
                exitAfterDrain = true
                return true
            }
            exitAfterDrain = false
            if let recovery = checkpoint.resourceRecovery, recovery.phase == .paused {
                guard let request = latest.alignmentRequest, request.resumesResourcePause == true,
                      request.id != recovery.alignmentRequestID else {
                    // A timer, restart, location update, or ordinary settings
                    // save cannot retry a failed restoration indefinitely.
                    cancelLocationRequest()
                    return true
                }
                checkpoint.resourceRecovery = nil
                clearFailure()
                try persist()
            }
            let instant = now()
            let locationChanged = try updateLocationState(document: latest, reasons: reasons, now: instant)
            let currentAppearance = appearance()
            let persistAlignmentContext = changed || recoveredState || locationChanged
                || !reasons.isDisjoint(with: [.start, .clock, .wake, .sleep, .appearance])
            if try await evaluateAlignment(document: latest, at: instant, appearance: currentAppearance,
                                           persistContext: persistAlignmentContext) {
                return true
            }
            // Registration can be delayed. Clock events after the user's enable
            // baseline remain due even if this is the first launched instance.
            let lastCheck = checkpoint.lastCheckedAt ?? latest.activatedAt
            // Restart establishes a fresh appearance baseline. A theme change
            // while the agent was absent has no observed trigger timestamp.
            let isInitialObservation = !observedAppearanceInSession
            observedAppearanceInSession = true
            let change = !isInitialObservation && checkpoint.observedAppearance != nil
                && checkpoint.observedAppearance != currentAppearance
                ? AutomationAppearanceChange(appearance: currentAppearance, at: instant) : nil
            let scheduler = AutomationScheduler(timeZone: timeZone())
            let lower = min(lastCheck, instant)
            var candidate = scheduler.latestDue(document: latest, after: lower, through: instant,
                appearanceChange: change, locationState: checkpoint.locationState,
                consumedSolarIDs: Set(checkpoint.consumedSolarIDs))
            let hadDeferred = checkpoint.deferredOccurrence != nil
            if let deferred = eligibleDeferred(in: latest),
               candidate == nil || deferred.scheduledAt > candidate!.scheduledAt
                || (deferred.scheduledAt == candidate!.scheduledAt && deferred.ruleIndex < candidate!.ruleIndex) {
                candidate = deferred
            }
            let waitingForSolarLocation = candidate == nil && deferredSolarStillConfigured(in: latest)
                && AutomationLocationPolicy.resolvedLocation(document: latest, state: checkpoint.locationState,
                    now: instant, timeZone: timeZone()) == nil
            if !waitingForSolarLocation { checkpoint.deferredOccurrence = nil }
            checkpoint.observedAppearance = currentAppearance
            checkpoint.lastSeenDocumentRevision = latest.revision
            // Preserve the high-water mark through backwards clock adjustments.
            // Already-processed wall-clock events must not be replayed.
            checkpoint.lastCheckedAt = max(lastCheck, instant)
            if let candidate, !checkpoint.hasProcessed(candidate) {
                try await execute(candidate, expectedDocument: latest)
                // Also catch a stop whose file notification was missed while the
                // backend was running. This does not retry a Busy result.
                self.reasons.insert(.configuration)
            } else if changed || recoveredState || hadDeferred || change != nil || locationChanged
                || !reasons.isDisjoint(with: [.start, .clock, .wake, .sleep, .appearance]) {
                try persistIfChanged()
            }
            return true
        } catch {
            cancelLocationRequest()
            stateFailure = true
            recordFailure(error)
            return true
        }
    }

    /// The request is durable, but its target is deliberately not. A busy delay,
    /// location fix, or preset edit must resolve against the current instant.
    private func evaluateAlignment(document: AutomationDocument, at instant: Date,
                                   appearance currentAppearance: AutomationAppearance,
                                   persistContext: Bool) async throws -> Bool {
        guard let request = document.alignmentRequest, request.presetID == document.activePresetID else { return false }
        let previousAlignment = checkpoint.alignment
        if checkpoint.alignment?.requestID != request.id {
            checkpoint.alignment = AutomationAlignmentState(request: request, updatedAt: instant)
        }
        guard checkpoint.alignment?.phase.isTerminal != true else { return false }
        checkpoint.deferredOccurrence = nil
        checkpoint.lastSeenDocumentRevision = document.revision
        checkpoint.lastCheckedAt = max(checkpoint.lastCheckedAt ?? instant, instant)
        checkpoint.observedAppearance = currentAppearance
        observedAppearanceInSession = true
        let scheduler = AutomationScheduler(timeZone: timeZone())
        guard let target = scheduler.currentTarget(document: document, at: instant,
            appearance: currentAppearance, locationState: checkpoint.locationState) else {
            let needsLocation = document.rules.contains { $0.trigger.isSolar }
                && AutomationLocationPolicy.resolvedLocation(document: document, state: checkpoint.locationState,
                now: instant, timeZone: timeZone()) == nil
            var waiting = AutomationAlignmentState(request: request, phase: .waiting,
                waitingReason: needsLocation ? .location : .condition,
                updatedAt: previousAlignment?.updatedAt ?? instant)
            let waitingChanged = waiting != previousAlignment
            if waitingChanged { waiting.updatedAt = instant }
            checkpoint.alignment = waiting
            clearFailure()
            // Advancing the in-memory high-water mark needs no disk write while
            // the same request is still waiting. Real context changes and the
            // first waiting transition remain durable.
            if waitingChanged || persistContext { try persistIfChanged() }
            return true
        }
        let occurrence = AutomationOccurrence(ruleID: target.ruleID, targetID: target.targetID,
            scheduledAt: target.scheduledAt, ruleIndex: target.ruleIndex, solarEventID: target.solarEventID,
            alignmentRequestID: request.id)
        if let previous = checkpoint.recentResults.last(where: { $0.occurrence.id == occurrence.id }) {
            checkpoint.record(previous)
            try persistIfChanged()
            return false
        }
        checkpoint.alignment?.ruleID = target.ruleID; checkpoint.alignment?.targetID = target.targetID
        checkpoint.alignment?.waitingReason = nil; checkpoint.alignment?.phase = .requested
        checkpoint.alignment?.updatedAt = instant; checkpoint.alignment?.message = nil
        try await execute(occurrence, expectedDocument: document)
        reasons.insert(.configuration)
        return true
    }

    private func eligibleDeferred(in document: AutomationDocument) -> AutomationOccurrence? {
        guard let pending = checkpoint.deferredOccurrence,
              pending.alignmentRequestID == nil,
              let index = document.rules.firstIndex(where: { $0.id == pending.ruleID }),
              document.globalEnabled, document.activatedAt < pending.scheduledAt else { return nil }
        let rule = document.rules[index]
        guard rule.targetID == pending.targetID, rule.activatedAt < pending.scheduledAt else { return nil }
        if rule.trigger.isSolar {
            guard !checkpoint.hasProcessed(pending),
                  checkpoint.locationState.solarContextBaseline.map({ $0 < pending.scheduledAt }) != false,
                  AutomationLocationPolicy.resolvedLocation(document: document, state: checkpoint.locationState,
                    now: now(), timeZone: timeZone()) != nil else { return nil }
            var oneRule = document
            oneRule.rules = [rule]
            // Refresh a busy solar occurrence after a cache update. Its stable
            // identity survives jitter, but its execution time must be current.
            guard let refreshed = AutomationScheduler(timeZone: timeZone()).latestDue(document: oneRule,
                after: pending.scheduledAt.addingTimeInterval(-172800), through: now(),
                locationState: checkpoint.locationState, consumedSolarIDs: Set(checkpoint.consumedSolarIDs)),
                refreshed.solarEventID == pending.solarEventID else { return nil }
            return AutomationOccurrence(ruleID: rule.id, targetID: rule.targetID,
                scheduledAt: refreshed.scheduledAt, ruleIndex: index, solarEventID: refreshed.solarEventID)
        }
        return AutomationOccurrence(ruleID: pending.ruleID, targetID: pending.targetID,
                                    scheduledAt: pending.scheduledAt, ruleIndex: index, solarEventID: pending.solarEventID)
    }

    private func deferredSolarStillConfigured(in document: AutomationDocument) -> Bool {
        guard let pending = checkpoint.deferredOccurrence, pending.solarEventID != nil,
              document.activatedAt < pending.scheduledAt,
              checkpoint.locationState.solarContextBaseline.map({ $0 < pending.scheduledAt }) != false,
              let rule = document.rules.first(where: { $0.id == pending.ruleID }),
              rule.targetID == pending.targetID, rule.activatedAt < pending.scheduledAt,
              !checkpoint.hasProcessed(pending) else { return false }
        return rule.trigger.isSolar
    }

    private func cancelLocationRequest() {
        pendingLocationUpdate = nil
        if locationRequestActive { locationRequestHandler?(false) }
        locationRequestActive = false
        if checkpoint.locationState.status == .requesting {
            checkpoint.locationState.status = checkpoint.locationState.fix == nil ? .idle : .ready
            checkpoint.locationState.requestedAt = nil
        }
    }

    /// The manual request is a temporary writer barrier, not service shutdown.
    /// This serial loop reaches it only after its started backend has exited.
    private func handleManualBarrier() throws -> Bool {
        guard let request = try control.manualRequest() else { manualBarrierActive = false; return false }
        if let completion = try control.manualCompletion(for: request) {
            manualBarrierActive = false
            if checkpoint.handledManualRequestID != request.requestID {
                if request.purpose == .locationAuthorization {
                    if let identity = checkpoint.deferredOccurrence?.solarEventID { checkpoint.consumeSolar(identity) }
                    checkpoint.deferredOccurrence = nil
                    checkpoint.lastCheckedAt = max(checkpoint.lastCheckedAt ?? completion.completedAt, completion.completedAt)
                    // Permission setup may change access while the restored
                    // helper waits behind the barrier. Retry once under saved
                    // policy, and never repeat this reset for the same completion.
                    checkpoint.locationState.lastAttemptAt = nil
                    observedAppearanceInSession = false
                }
                // Library mutations only pause writers. Keep event checkpoints,
                // deferred work and location timing for ordinary catch-up.
                checkpoint.handledManualRequestID = request.requestID
                clearFailure()
                try persist()
                reasons.insert(.timer)
            }
            return false
        }
        manualBarrierActive = true
        if request.purpose == .locationAuthorization { cancelLocationRequest() }
        guard try control.manualOwnerIsActive(for: request) else {
            throw AutomationStoreError.io("A manual wallpaper operation did not complete. Inspect the current operation before resuming automation.")
        }
        if acknowledgedManual != request.requestID {
            if checkpoint.recentResults.contains(where: { $0.outcome == .uncertain }) { try confirmNoWriters() }
            if request.purpose == .locationAuthorization {
                if let identity = checkpoint.deferredOccurrence?.solarEventID { checkpoint.consumeSolar(identity) }
                checkpoint.deferredOccurrence = nil
            }
            clearFailure()
            try persistIfChanged()
            try control.acknowledgeManual(request, session: session)
            acknowledgedManual = request.requestID
        }
        return true
    }

    private func updateLocationState(document: AutomationDocument, reasons: Set<AutomationEvaluationReason>,
                                     now instant: Date) throws -> Bool {
        let before = checkpoint.locationState
        if !AutomationLocationPolicy.needsAutomaticLocation(document) {
            cancelLocationRequest(); pendingLocationUpdate = nil
        } else {
            if let update = pendingLocationUpdate {
                pendingLocationUpdate = nil
                if locationRequestActive {
                    locationRequestActive = false
                    checkpoint.locationState = AutomationLocationPolicy.applying(update,
                        to: checkpoint.locationState, now: instant, timeZone: timeZone())
                }
            }
            if checkpoint.locationState.status == .requesting, !locationRequestActive {
                checkpoint.locationState.status = .failed
                checkpoint.locationState.failureMessage = "The previous location request ended before a result was recorded."
                checkpoint.locationState.requestedAt = nil
            }
            let force = !reasons.isDisjoint(with: [.start, .wake, .clock])
            if AutomationLocationPolicy.shouldRequest(document: document, state: checkpoint.locationState,
                now: instant, timeZone: timeZone(), force: force) {
                checkpoint.locationState.status = .requesting
                checkpoint.locationState.requestedAt = instant
                checkpoint.locationState.lastAttemptAt = instant
                // Persist request authority before dispatching a native effect.
                try persist()
                locationRequestActive = true
                locationRequestHandler?(true)
            }
        }
        AutomationLocationPolicy.reconcileContext(document: document, state: &checkpoint.locationState,
                                                  now: instant, timeZone: timeZone())
        return before != checkpoint.locationState
    }

    private func execute(_ occurrence: AutomationOccurrence, expectedDocument: AutomationDocument,
                         mayRepairResources: Bool = true) async throws {
        do { try validateInstallation() }
        catch { try finish(occurrence, outcome: .failed, message: error.localizedDescription); return }
        guard try mayStart(expectedDocument) else {
            try deferOccurrence(occurrence)
            reasons.insert(.configuration)
            return
        }
        let listed: BackendEvent
        do { listed = try await backend.run(BackendArguments.list, command: .list) }
        catch let failure as BackendFailure where failure.code == "busy" {
            try deferOccurrence(occurrence)
            return
        } catch {
            guard try mayStart(expectedDocument) else {
                try deferOccurrence(occurrence)
                reasons.insert(.configuration)
                return
            }
            if mayRepairResources {
                try finish(occurrence, outcome: .failed, message: error.localizedDescription)
            } else {
                try pauseResources(occurrence, document: expectedDocument,
                    message: "The restored wallpaper could not be verified. \(error.localizedDescription)")
            }
            return
        }
        // Recheck after the awaited read: app replacement, user edits, and stop
        // requests may have arrived while listing. Nothing may launch before this.
        guard try executionIntentIsCurrent(occurrence, document: expectedDocument) else { return }
        guard listed.capabilities?.activationV1 == true else {
            let message = "This installation does not support the automation selection contract."
            if mayRepairResources { try finish(occurrence, outcome: .failed, message: message) }
            else { try pauseResources(occurrence, document: expectedDocument, message: message) }
            return
        }
        guard listed.backendState == "ready" else {
            let message = "The wallpaper library requires attention before automatic switching can continue."
            if mayRepairResources { try finish(occurrence, outcome: .failed, message: message) }
            else { try pauseResources(occurrence, document: expectedDocument, message: message) }
            return
        }
        guard try validateCatalogCompatibility(listed, for: occurrence) else { return }
        guard let target = listed.items?.first(where: { $0.id == occurrence.targetID }),
              target.isReadyForActivation else {
            if mayRepairResources, try await restoreResources(occurrence, document: expectedDocument, listed: listed) {
                // Bound this attempt to one repair. The fresh list and all
                // current-intent checks must succeed before selection starts.
                try await execute(occurrence, expectedDocument: expectedDocument, mayRepairResources: false)
            } else if !mayRepairResources {
                try pauseResources(occurrence, document: expectedDocument,
                    message: "Resource restoration did not leave the rule's wallpaper available. Inspect its resources before resuming automatic switching.")
            }
            return
        }
        try markPending(occurrence)
        guard try mayStart(expectedDocument) else {
            try deferOccurrence(occurrence)
            reasons.insert(.configuration)
            return
        }
        let result: BackendEvent
        do {
            result = try await backend.run(BackendArguments.activate(id: occurrence.targetID), command: .activate)
            // A backend promise only resolves after its started process exits and
            // output is drained. Never cancel this task to stop the service.
        } catch let failure as BackendFailure where failure.code == "busy" {
            try deferOccurrence(occurrence)
            return
        } catch {
            let unknown = (error as? BackendFailure)?.code == "protocol_error"
            if !mayRepairResources || checkpoint.lastResourceRepair?.occurrenceID == occurrence.id {
                try pauseResources(occurrence, document: expectedDocument,
                    message: "The wallpaper resources were restored, but automatic activation did not complete. Inspect the wallpaper and explicitly resume automatic switching. \(error.localizedDescription)",
                    uncertain: unknown)
                return
            }
            if try await recoverTargetAfterActivationFailure(occurrence, document: expectedDocument, error: error) { return }
            try finish(occurrence, outcome: unknown ? .uncertain : .failed, message: error.localizedDescription)
            return
        }
        // A checkpoint-save error must not relabel a committed activation as failed.
        let restorationWarning = checkpoint.lastResourceRepair?.occurrenceID == occurrence.id
            ? checkpoint.lastResourceRepair?.reloadWarning : nil
        let warnings = [restorationWarning, result.reloadWarning].compactMap { $0 }
        try finish(occurrence, outcome: result.status == "unchanged" ? .skipped : .applied,
                   message: warnings.isEmpty ? nil : warnings.joined(separator: "\n"))
    }

    /// A cache can disappear between a ready list and the activation writer.
    /// Only a definite failed selection plus fresh resource evidence can
    /// authorize the one repair attempt. An uncertain selection is never replayed.
    private func recoverTargetAfterActivationFailure(_ occurrence: AutomationOccurrence,
                                                     document: AutomationDocument, error: Error) async throws -> Bool {
        guard let failure = error as? BackendFailure,
              ["not_found", "validation_failed", "unsafe_entry"].contains(failure.code),
              try mayStart(document) else { return false }
        let listed: BackendEvent
        do { listed = try await backend.run(BackendArguments.list, command: .list) }
        catch { return false } // Preserve the original activation failure.
        guard try executionIntentIsCurrent(occurrence, document: document) else { return true }
        guard listed.backendState == "ready" else { return false }
        guard try validateCatalogCompatibility(listed, for: occurrence) else { return true }
        if let item = listed.items?.first(where: { $0.id == occurrence.targetID }),
           item.isReadyForActivation { return false }
        if try await restoreResources(occurrence, document: document, listed: listed) {
            try await execute(occurrence, expectedDocument: document, mayRepairResources: false)
        }
        return true
    }

    /// Every fresh list must authorize compatibility before resource repair or
    /// activation. A catalog failure is terminal, not a missing-media pause.
    private func validateCatalogCompatibility(_ listed: BackendEvent, for occurrence: AutomationOccurrence) throws -> Bool {
        let compatibility = listed.catalogCompatibility ?? .unknown
        guard compatibility.permitsActivation else {
            try finish(occurrence, outcome: .failed, message: compatibility.failure.localizedDescription)
            return false
        }
        return true
    }

    /// Revalidate authority after every awaited read or resource write. The
    /// original winner is never replaced by an older available wallpaper.
    private func executionIntentIsCurrent(_ occurrence: AutomationOccurrence,
                                          document expectedDocument: AutomationDocument) throws -> Bool {
        do { try validateInstallation() }
        catch { try finish(occurrence, outcome: .failed, message: error.localizedDescription); return false }
        guard try mayStart(expectedDocument) else {
            try deferOccurrence(occurrence)
            reasons.insert(.configuration)
            return false
        }
        if (occurrence.alignmentRequestID != nil && pendingLocationUpdate != nil)
            || (occurrence.solarEventID != nil && (pendingLocationUpdate != nil
                || AutomationLocationPolicy.resolvedLocation(document: expectedDocument,
                    state: checkpoint.locationState, now: now(), timeZone: timeZone()) == nil)) {
            try deferOccurrence(occurrence)
            reasons.insert(.location)
            return false
        }
        let currentInstant = now()
        let currentAppearance = appearance()
        if occurrence.alignmentRequestID != nil {
            let current = AutomationScheduler(timeZone: timeZone()).currentTarget(document: expectedDocument,
                at: currentInstant, appearance: currentAppearance, locationState: checkpoint.locationState)
            if current?.ruleID != occurrence.ruleID || current?.targetID != occurrence.targetID
                || current?.solarEventID != occurrence.solarEventID || current?.ruleIndex != occurrence.ruleIndex {
                try deferOccurrence(occurrence)
                reasons.insert(.timer)
                return false
            }
        }
        let laterAppearance = checkpoint.observedAppearance != currentAppearance
            ? AutomationAppearanceChange(appearance: currentAppearance, at: currentInstant) : nil
        if occurrence.alignmentRequestID == nil, AutomationScheduler(timeZone: timeZone()).latestDue(document: expectedDocument,
            after: occurrence.scheduledAt, through: currentInstant, appearanceChange: laterAppearance,
            locationState: checkpoint.locationState, consumedSolarIDs: Set(checkpoint.consumedSolarIDs)) != nil {
            // Listing is read-only. If a newer trigger arrived while it was
            // suspended, select that event before launching any obsolete writer.
            try deferOccurrence(occurrence)
            reasons.insert(.timer)
            return false
        }
        return true
    }

    private func markPending(_ occurrence: AutomationOccurrence) throws {
        checkpoint.pendingOccurrence = occurrence
        if occurrence.alignmentRequestID != nil {
            checkpoint.alignment?.phase = .applying
            checkpoint.alignment?.waitingReason = nil
            let currentInstant = now()
            checkpoint.alignment?.updatedAt = currentInstant
            // Include the time spent listing in the initial event baseline.
            checkpoint.lastCheckedAt = max(checkpoint.lastCheckedAt ?? currentInstant, currentInstant)
            checkpoint.observedAppearance = appearance()
        }
        try persist()
    }

    private func restoreResources(_ occurrence: AutomationOccurrence, document expected: AutomationDocument,
                                  listed: BackendEvent) async throws -> Bool {
        guard checkpoint.lastResourceRepair?.occurrenceID != occurrence.id else {
            try pauseResources(occurrence, document: expected,
                message: "The rule's wallpaper became unavailable again after restoration. Inspect its resources and explicitly resume automatic switching.")
            return false
        }
        guard listed.capabilities?.resourceMaintenanceV1 == true,
              let target = listed.items?.first(where: { $0.id == occurrence.targetID }),
              target.resourceState == "missing", !target.ownershipChanged,
              target.canRepair, target.protectionState == "protected" else {
            try pauseResources(occurrence, document: expected,
                message: "The rule's wallpaper is unavailable and this installation has no verified recovery copy it can restore. Restore or replace that wallpaper, then explicitly resume automatic switching.")
            return false
        }
        var restorationCompleted = false
        do {
            let preview = try await backend.run(BackendArguments.maintainResources(ids: [occurrence.targetID], dryRun: true),
                                                command: .resources)
            guard try executionIntentIsCurrent(occurrence, document: expected) else { return false }
            guard let report = preview.resourceReport, report.repairCount == 1, report.protectCount == 0,
                  report.unavailableCount == 0, report.blockedCount == 0, report.items.count == 1,
                  report.items.first?.id == occurrence.targetID, report.items.first?.action == .repair else {
                try pauseResources(occurrence, document: expected,
                    message: "The rule's wallpaper could not be restored from a verified recovery copy. Inspect its resources before resuming automatic switching.")
                return false
            }
            checkpoint.resourceRecovery = AutomationResourceRecovery(phase: .repairing,
                targetID: occurrence.targetID, alignmentRequestID: expected.alignmentRequest?.id, updatedAt: now())
            try markPending(occurrence)
            guard try executionIntentIsCurrent(occurrence, document: expected) else { return false }
            let result = try await backend.run(BackendArguments.maintainResources(ids: [occurrence.targetID],
                dryRun: false, planToken: report.planToken), command: .resources)
            guard result.status != "partial", result.resourceReport?.failure == nil else {
                let details = [result.resourceReport?.failure ?? "Wallpaper restoration did not complete.",
                               result.reloadWarning].compactMap { $0 }.joined(separator: "\n")
                throw BackendFailure(code: "resource_recovery_failed",
                    message: details)
            }
            restorationCompleted = true
            checkpoint.lastResourceRepair = AutomationResourceRepairReceipt(occurrenceID: occurrence.id,
                completedAt: now(), reloadWarning: result.reloadWarning.map(boundedMessage))
            // This write has drained naturally. A changed intent may suppress
            // activation, but never cancels or rolls back its restored resources.
            checkpoint.resourceRecovery = nil
            guard try executionIntentIsCurrent(occurrence, document: expected) else { return false }
            return true
        } catch let failure as BackendFailure where !restorationCompleted
            && ["busy", "catalog_changed"].contains(failure.code) {
            // For scoped repair, these typed failures leave no committed
            // resource change. Postcommit conflicts return partial instead;
            // incomplete rollback returns recovery_required and stays paused.
            // Reconsider with a fresh preview instead of replaying the token.
            try deferOccurrence(occurrence)
            return false
        } catch {
            let context = restorationCompleted
                ? "The wallpaper resources were restored, but automatic switching could not safely continue."
                : "Automatic wallpaper restoration failed."
            try pauseResources(occurrence, document: expected,
                message: "\(context) Inspect the wallpaper and explicitly resume automatic switching. \(error.localizedDescription)",
                uncertain: !restorationCompleted && (error as? BackendFailure)?.code == "protocol_error")
            reasons.insert(.configuration)
            return false
        }
    }

    private func pauseResources(_ occurrence: AutomationOccurrence, document: AutomationDocument,
                                message: String, uncertain: Bool = false) throws {
        let message = boundedMessage(message)
        checkpoint.record(AutomationExecutionResult(occurrence: occurrence, outcome: uncertain ? .uncertain : .failed,
            completedAt: now(), message: message))
        checkpoint.resourceRecovery = AutomationResourceRecovery(phase: .paused,
            targetID: occurrence.targetID, alignmentRequestID: document.alignmentRequest?.id,
            updatedAt: now(), message: message)
        clearFailure()
        try persist()
    }

    private func mayStart(_ expected: AutomationDocument) throws -> Bool {
        guard try control.stopRequest() == nil && storage.loadRules() == expected && expected.globalEnabled else { return false }
        if let request = try control.manualRequest() {
            return try control.manualCompletion(for: request) != nil && checkpoint.handledManualRequestID == request.requestID
        }
        return true
    }

    private func deferOccurrence(_ occurrence: AutomationOccurrence) throws {
        if checkpoint.resourceRecovery?.phase == .repairing { checkpoint.resourceRecovery = nil }
        checkpoint.pendingOccurrence = nil
        if let requestID = occurrence.alignmentRequestID, checkpoint.alignment?.requestID == requestID {
            checkpoint.deferredOccurrence = nil
            checkpoint.alignment?.phase = .waiting
            checkpoint.alignment?.waitingReason = .busy
            checkpoint.alignment?.updatedAt = now()
        } else { checkpoint.deferredOccurrence = occurrence }
        try persist()
    }

    private func finish(_ occurrence: AutomationOccurrence, outcome: AutomationOutcome, message: String?) throws {
        if checkpoint.resourceRecovery?.phase == .repairing { checkpoint.resourceRecovery = nil }
        checkpoint.record(AutomationExecutionResult(occurrence: occurrence, outcome: outcome,
            completedAt: now(), message: message.map(boundedMessage)))
        clearFailure()
        try persist()
    }

    private func clearFailure() {
        checkpoint.failureMessage = nil
        checkpoint.failureAt = nil
    }

    private func recordFailure(_ error: Error) {
        let message = boundedMessage(error.localizedDescription)
        reportError?(message)
        if checkpoint.failureMessage != message {
            checkpoint.failureMessage = message
            checkpoint.failureAt = now()
        }
        do { try persistIfChanged() }
        catch { reportError?("Could not save automation failure: \(error.localizedDescription)") }
    }

    private func boundedMessage(_ message: String) -> String {
        // Limit bytes rather than Characters: a long diagnostic can contain
        // multibyte text and must still fit the durable store's strict bound.
        var bytes = Array(message.utf8.prefix(8192))
        if let result = String(bytes: bytes, encoding: .utf8) { return result }
        while !bytes.isEmpty {
            bytes.removeLast()
            if let result = String(bytes: bytes, encoding: .utf8) { return result }
        }
        return ""
    }

    private func persistIfChanged() throws {
        let saved = try storage.loadRuntime()
        guard saved != checkpoint else { return }
        try persist()
    }

    private func persist() throws {
        checkpoint = try storage.saveRuntime(checkpoint, expectedRevision: checkpointRevision, now: now())
        checkpointRevision = checkpoint.revision
    }
}
