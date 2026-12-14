import AppKit
import Observation
import PhontoCore

/// Explicit acquisition state is retained by the overview, independently of a
/// manual coordinate draft. Only the view model may commit configuration.
@MainActor @Observable
final class AutomationLocationFormModel {
    struct Coordinate: Equatable { let latitude: Double; let longitude: Double }
    var coordinate: Coordinate?
    var updatedAt: Date?
    var timeZoneIdentifier: String?
    var busy = false
    var error: String?
    var authorizationDenied = false
    var automaticBusy = false
    private(set) var automaticSetupAttempted = false
    var automaticPermissionAllowed = false
    var manualEntryAllowed: Bool { true }
    var canEditManualCoordinates: Bool { !busy && !automaticBusy }
    var automaticError: String? { setupNeedsRepair ? setupError : (backgroundError ?? setupError) }
    var automaticAuthorizationDenied: Bool { setupDenied || backgroundDenied }
    var automaticSetupRequired: Bool { setupNeedsRepair || backgroundNeedsRepair }
    private var setupError: String?
    private var setupDenied = false
    private var setupNeedsRepair = false
    private var backgroundError: String?
    private var backgroundDenied = false
    private var backgroundNeedsRepair = false
    private var setupFinishedAt: Date?
    private var setupLifecycleFailure = false
    @ObservationIgnored private let provider: any AutomationLocationProviding
    @ObservationIgnored private var requestTask: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var automaticOperationID: UUID?
    @ObservationIgnored private var automaticIntentID: UUID?

    init(provider: (any AutomationLocationProviding)? = nil, initialState: AutomationLocationState? = nil) {
        self.provider = provider ?? SystemAutomationLocationProvider()
        // Reading the page never requests permission or creates a native manager.
        receiveAutomaticState(initialState, savedLocation: nil, backgroundExpected: true)
    }

    @discardableResult func request() -> Task<Void, Never>? {
        guard let token = beginRequest() else { return nil }
        let task = Task { _ = await acquireLocation(token: token) }
        requestTask = task
        return task
    }

    func acquireLocation() async -> AutomationLocationFix? {
        guard let token = beginRequest() else { return nil }
        return await acquireLocation(token: token)
    }

    private func beginRequest() -> UUID? {
        guard !busy, !automaticBusy, !Task.isCancelled else { return nil }
        let token = UUID(); generation = token
        busy = true; error = nil; authorizationDenied = false
        return token
    }

    private func acquireLocation(token: UUID) async -> AutomationLocationFix? {
        defer { if generation == token { busy = false } }
        guard generation == token, !Task.isCancelled else { return nil }
        let result = await provider.request(allowAuthorizationPrompt: true)
        guard generation == token, !Task.isCancelled else { return nil }
        busy = false
        switch result {
        case .fix(let fix):
            guard Self.isFresh(fix) else {
                error = L10n.text(fix.systemTimeZoneID == TimeZone.current.identifier
                    ? "automation.location_stale" : "automation.location_timezone_changed")
                return nil
            }
            accept(fix)
            // One-time success can clear a sampling error, never a helper grant
            // denial or an unfinished authorization handoff.
            if !setupNeedsRepair && !setupDenied { setupError = nil }
            return fix
        case .denied:
            authorizationDenied = true; error = L10n.text("automation.location_denied")
        case .failed, .unavailable:
            error = L10n.text("automation.location_update_failed")
        }
        return nil
    }

    func cancel() {
        generation = UUID(); provider.cancel()
        requestTask?.cancel(); requestTask = nil; busy = false
        cancelAutomaticIntent()
    }

    func beginAutomaticSetup() -> UUID? {
        guard !busy, !automaticBusy else { return nil }
        let token = UUID()
        automaticOperationID = token; automaticIntentID = token
        automaticSetupAttempted = true
        automaticBusy = true; setupError = nil; setupDenied = false; setupNeedsRepair = false; setupLifecycleFailure = false
        return token
    }

    func cancelAutomaticIntent() { automaticIntentID = nil }

    func clearSetupFeedback() {
        automaticSetupAttempted = false; setupError = nil; setupDenied = false; setupNeedsRepair = false
        setupFinishedAt = nil; setupLifecycleFailure = false
        error = nil; authorizationDenied = false
    }

    /// Returns whether the current explicit intent may be persisted. Permission,
    /// acquisition and lifecycle failure remain distinct outcomes.
    func finishAutomaticSetup(_ outcome: AutomationLocationSetupOutcome, token: UUID) -> Bool {
        guard automaticOperationID == token else { return false }
        let currentIntent = automaticIntentID == token
        let applies = currentIntent && outcome.canEnableAutomaticUpdates
        automaticOperationID = nil; automaticIntentID = nil; automaticBusy = false
        if currentIntent, !outcome.cancelled, outcome.evidence?.cancelled != true { setupFinishedAt = Date() }
        if let evidence = outcome.evidence {
            automaticPermissionAllowed = evidence.authorization == .authorized
        }
        if let _ = outcome.failure {
            setupError = L10n.text("automation.location_setup_incomplete"); setupNeedsRepair = true; setupLifecycleFailure = true
        } else if !currentIntent || outcome.cancelled || outcome.evidence?.cancelled == true {
            setupError = nil
        } else if outcome.evidence?.authorization == .denied || outcome.evidence?.authorization == .restricted {
            setupDenied = true; setupNeedsRepair = true
            setupError = L10n.text("automation.location_denied")
        } else if applies {
            backgroundDenied = false; backgroundNeedsRepair = false; backgroundError = nil
            if outcome.evidence?.usableFix == true, let fix = outcome.evidence?.fix, Self.isFresh(fix) {
                accept(fix); error = nil; authorizationDenied = false; setupError = nil
            } else {
                setupError = L10n.text("automation.location_update_failed")
            }
        } else if outcome.evidence != nil {
            setupError = L10n.text("automation.location_failed_short"); setupNeedsRepair = true
        }
        return applies
    }

    private func accept(_ fix: AutomationLocationFix) {
        coordinate = Coordinate(latitude: fix.latitude, longitude: fix.longitude)
        updatedAt = fix.timestamp; timeZoneIdentifier = fix.systemTimeZoneID
    }

    static func isFresh(_ fix: AutomationLocationFix, now: Date = Date()) -> Bool {
        fix.isValid && fix.systemTimeZoneID == TimeZone.current.identifier &&
            (-30...AutomationLocationPolicy.maximumFixAge).contains(now.timeIntervalSince(fix.timestamp))
    }

    /// History is relevant only to a currently needed background acquisition.
    /// Compare timestamps, not just enum cases, and never infer the helper's
    /// permission from a successful manager-only Locate request.
    func receiveAutomaticState(_ state: AutomationLocationState?, savedLocation: AutomationLocation?,
                               backgroundExpected: Bool, now: Date = Date()) {
        guard !automaticBusy else { return }
        backgroundError = nil; backgroundDenied = false; backgroundNeedsRepair = false
        guard backgroundExpected, let state else { return }
        if let setupFinishedAt, state.lastAttemptAt.map({ $0 <= setupFinishedAt }) ?? true { return }
        switch state.status {
        case .denied, .unavailable:
            automaticPermissionAllowed = false
            backgroundDenied = state.status == .denied
            backgroundNeedsRepair = true
            backgroundError = L10n.text(state.status == .denied
                ? "automation.location_denied" : "automation.location_failed_short")
        case .failed:
            let savedSuccess = savedLocation.flatMap { location -> Date? in
                guard location.source == .oneTime, location.isValid,
                      location.timeZoneIdentifier == TimeZone.current.identifier,
                      let captured = location.capturedAt,
                      (-30...AutomationLocationPolicy.maximumCacheAge).contains(now.timeIntervalSince(captured)) else { return nil }
                return captured
            }
            let localSuccess = updatedAt.flatMap { captured -> Date? in
                timeZoneIdentifier == TimeZone.current.identifier &&
                    (-30...AutomationLocationPolicy.maximumCacheAge).contains(now.timeIntervalSince(captured)) ? captured : nil
            }
            let success = [localSuccess, savedSuccess].compactMap { $0 }.max()
            if let success, state.lastAttemptAt.map({ $0 <= success }) ?? true { return }
            backgroundError = L10n.text("automation.location_update_failed")
        case .ready:
            automaticPermissionAllowed = true
            if !setupLifecycleFailure { setupError = nil; setupDenied = false; setupNeedsRepair = false }
        case .idle, .requesting: break
        }
    }

    func openSettings() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
            NSWorkspace.shared.open(url)
        }
    }

    enum SnapshotIssue: Equatable { case missing, timeZoneChanged, expired }
    static func snapshotIssue(_ location: AutomationLocation?, automatic: Bool,
                              now: Date = Date(), timeZone: TimeZone = .current) -> SnapshotIssue? {
        guard let location, location.isValid else { return .missing }
        guard location.timeZoneIdentifier == timeZone.identifier else { return .timeZoneChanged }
        if automatic {
            guard location.source != nil, let captured = location.capturedAt,
                  (-30...AutomationLocationPolicy.maximumCacheAge).contains(now.timeIntervalSince(captured)) else { return .expired }
        }
        return nil
    }
}
