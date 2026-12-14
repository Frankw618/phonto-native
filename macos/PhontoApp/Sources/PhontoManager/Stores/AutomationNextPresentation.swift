import Foundation
import Observation
import PhontoCore

/// An immutable presentation query. The full document is validated before
/// reducing it to the active scheduling inputs; names, inactive presets and
/// execution history do not cause repeated astronomical searches.
struct AutomationNextRequest: Sendable {
    struct Basis: Equatable, Sendable {
        let presetID: UUID
        let activatedAt: Date
        let rules: [AutomationRule]
        let location: AutomationLocation?
        let solarContextBaseline: Date?
        let consumedSolarIDs: Set<String>
        let timeZone: TimeZone
    }

    let basis: Basis
    let now: Date
    let dayEnd: Date
    private let policyDocument: AutomationDocument
    private let locationState: AutomationLocationState?

    init?(document: AutomationDocument, now: Date, timeZone: TimeZone,
          locationState: AutomationLocationState?, consumedSolarIDs: Set<String>) {
        guard document.globalEnabled, (try? document.validate()) != nil,
              let preset = document.activePreset else { return nil }
        let hasSolar = preset.rules.contains { $0.trigger.isSolar }
        let policyDocument = AutomationDocument(globalEnabled: true, activatedAt: document.activatedAt,
            location: hasSolar ? document.location : nil, autoUpdateLocation: hasSolar && document.autoUpdateLocation,
            presets: [AutomationPreset(id: preset.id, name: "Active preset", rules: preset.rules)], activePresetID: preset.id)
        self.init(policyDocument: policyDocument, now: now, timeZone: timeZone,
            locationState: hasSolar ? locationState : nil, consumedSolarIDs: hasSolar ? consumedSolarIDs : [])
    }

    private init?(policyDocument: AutomationDocument, now: Date, timeZone: TimeZone,
                  locationState: AutomationLocationState?, consumedSolarIDs: Set<String>) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard now.timeIntervalSince1970.isFinite, let day = calendar.dateInterval(of: .day, for: now),
              let presetID = policyDocument.activePresetID else { return nil }
        let resolved = AutomationLocationPolicy.resolvedLocation(document: policyDocument,
            state: locationState, now: now, timeZone: timeZone)
        // Labels, source captions and fix timestamps do not affect solar math.
        // Keep the original policy below so expiry is re-evaluated exactly.
        let position = resolved.map { AutomationLocation(latitude: $0.latitude, longitude: $0.longitude,
            timeZoneIdentifier: $0.timeZoneIdentifier) }
        basis = Basis(presetID: presetID, activatedAt: policyDocument.activatedAt, rules: policyDocument.rules,
            location: position, solarContextBaseline: locationState?.solarContextBaseline,
            consumedSolarIDs: consumedSolarIDs, timeZone: timeZone)
        self.now = now; dayEnd = day.end
        self.policyDocument = policyDocument; self.locationState = locationState
    }

    func refreshed(at now: Date) -> Self? {
        Self(policyDocument: policyDocument, now: now, timeZone: basis.timeZone,
            locationState: locationState, consumedSolarIDs: basis.consumedSolarIDs)
    }

    func calculate() -> AutomationOccurrence? {
        // Resolve location at the captured instant once, then use precisely
        // that position and the original solar baseline in the pure scheduler.
        var document = policyDocument
        document.autoUpdateLocation = false
        document.location = basis.location
        let state = AutomationLocationState(solarContextBaseline: basis.solarContextBaseline)
        return AutomationScheduler(timeZone: basis.timeZone).nextOccurrence(document: document, after: now,
            locationState: state, consumedSolarIDs: basis.consumedSolarIDs)
    }
}

/// One bounded worker and one latest request. Reading during a SwiftUI body
/// schedules work but never publishes observable changes synchronously.
@MainActor @Observable
final class AutomationNextPresentation {
    typealias Calculator = @Sendable (AutomationNextRequest) async -> AutomationOccurrence?
    @ObservationIgnored private let calculator: Calculator
    @ObservationIgnored private let clock: @Sendable () -> Date
    @ObservationIgnored private var desired: AutomationNextRequest?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var cached: Result?
    private var publication: UInt64 = 0

    private struct Result {
        let request: AutomationNextRequest
        let occurrence: AutomationOccurrence?

        func isValid(for current: AutomationNextRequest) -> Bool {
            request.basis == current.basis && current.now >= request.now &&
                current.now < (occurrence?.scheduledAt ?? request.dayEnd)
        }
    }

    init(clock: @escaping @Sendable () -> Date = Date.init,
         calculator: @escaping Calculator = AutomationNextPresentation.calculate) {
        self.clock = clock; self.calculator = calculator
    }

    deinit { worker?.cancel() }

    func occurrence(for request: AutomationNextRequest?) -> AutomationOccurrence? {
        _ = publication
        guard let request else { reset(); return nil }
        updateDesired(request)
        if let cached, cached.isValid(for: request) { return cached.occurrence }
        startIfNeeded()
        return nil
    }

    func reset() {
        guard desired != nil || cached != nil else { return }
        generation &+= 1
        desired = nil; cached = nil
        // The pure synchronous calculation may already be running. Retain its
        // worker until completion so reset/re-enable cannot start a second one.
        worker?.cancel()
    }

    #if DEBUG
    /// Drains the bounded presentation work, including a coalesced replacement.
    func waitUntilIdle() async {
        while let worker { await worker.value }
    }
    #endif

    private func updateDesired(_ request: AutomationNextRequest) {
        if desired?.basis != request.basis || desired.map({ request.now < $0.now }) == true {
            generation &+= 1
            cached = nil
        }
        desired = request
    }

    private func startIfNeeded() {
        guard worker == nil, let request = desired else { return }
        let token = generation, calculator = calculator
        worker = Task.detached(priority: .utility) { [weak self] in
            let occurrence = await calculator(request)
            await self?.complete(occurrence, request: request, token: token, cancelled: Task.isCancelled)
        }
    }

    private func complete(_ occurrence: AutomationOccurrence?, request: AutomationNextRequest,
                          token: UInt64, cancelled: Bool) {
        worker = nil
        guard let latest = desired else { return }
        guard let current = latest.refreshed(at: clock()) else { reset(); return }
        updateDesired(current)
        let result = Result(request: request, occurrence: occurrence)
        if !cancelled, token == generation, result.isValid(for: current) {
            cached = result
            publication &+= 1
        } else {
            // A changed location, backwards clock, crossed event or new day
            // supersedes the old result. Only the newest query is calculated.
            startIfNeeded()
        }
    }

    nonisolated private static func calculate(_ request: AutomationNextRequest) async -> AutomationOccurrence? {
        request.calculate()
    }
}
