import Darwin
import Foundation
import PhontoCore
import Testing
@testable import PhontoManager

final class AutomationNextTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant: Date
    init(_ instant: Date) { self.instant = instant }
    func now() -> Date { lock.withLock { instant } }
    func advance(_ seconds: TimeInterval) { lock.withLock { instant.addTimeInterval(seconds) } }
}

actor AutomationNextTestProbe {
    private(set) var calls = 0
    private(set) var mainThreadCalls = 0
    private(set) var maximumActive = 0
    private var active = 0
    private var holdFirst: Bool
    private var gate: CheckedContinuation<Void, Never>?
    init(holdFirst: Bool = false) { self.holdFirst = holdFirst }

    func calculate(_ request: AutomationNextRequest, enteredOnMainThread: Bool) async -> AutomationOccurrence? {
        calls += 1; active += 1
        maximumActive = max(maximumActive, active)
        if enteredOnMainThread || (pthread_main_np() != 0) { mainThreadCalls += 1 }
        if calls == 1, holdFirst { await withCheckedContinuation { gate = $0 } }
        defer { active -= 1 }
        return request.calculate()
    }

    func release() { holdFirst = false; gate?.resume(); gate = nil }
}

private let nextTestID = "11111111-2222-4333-8444-555555555555"
private let nextTestNow = Date(timeIntervalSince1970: 1_792_238_400) // 2026-10-17 12:00 UTC
private let nextTestZone = TimeZone(secondsFromGMT: 0)!

private func nextTestDocument(rules: [AutomationRule]? = nil) -> AutomationDocument {
    AutomationDocument(globalEnabled: true, activatedAt: nextTestNow.addingTimeInterval(-86400),
        rules: rules ?? [AutomationRule(trigger: .daily(hour: 18, minute: 0), targetID: nextTestID,
            activatedAt: nextTestNow.addingTimeInterval(-86400))])
}

private func nextTestRequest(_ document: AutomationDocument, clock: AutomationNextTestClock,
                             state: AutomationLocationState? = nil,
                             consumed: Set<String> = []) throws -> AutomationNextRequest {
    try #require(AutomationNextRequest(document: document, now: clock.now(), timeZone: nextTestZone,
        locationState: state, consumedSolarIDs: consumed))
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct AutomationNextPresentationTests {
    @Test func clockPollsCoalesceIntoOneOffMainWorkerAndReadyResultsAreReused() async throws {
        let clock = AutomationNextTestClock(nextTestNow), probe = AutomationNextTestProbe(holdFirst: true)
        let presenter = AutomationNextPresentation(clock: clock.now) { request in
            await probe.calculate(request, enteredOnMainThread: (pthread_main_np() != 0))
        }
        let document = nextTestDocument()
        #expect(presenter.occurrence(for: try nextTestRequest(document, clock: clock)) == nil)
        while await probe.calls == 0 { await Task.yield() }
        for _ in 0..<40 {
            clock.advance(0.25)
            #expect(presenter.occurrence(for: try nextTestRequest(document, clock: clock)) == nil)
        }
        #expect(await probe.calls == 1)
        await probe.release(); await presenter.waitUntilIdle()
        let first = try #require(presenter.occurrence(for: try nextTestRequest(document, clock: clock)))
        for _ in 0..<40 {
            clock.advance(0.25)
            #expect(presenter.occurrence(for: try nextTestRequest(document, clock: clock)) == first)
        }
        #expect(await probe.calls == 1)
        #expect(await probe.maximumActive == 1)
        #expect(await probe.mainThreadCalls == 0)
    }

    @Test(arguments: [false, true]) func staleGenerationAndCancellationCannotPublishOrStartParallelWork(cancel: Bool) async throws {
        let clock = AutomationNextTestClock(nextTestNow), probe = AutomationNextTestProbe(holdFirst: true)
        let presenter = AutomationNextPresentation(clock: clock.now) { request in
            await probe.calculate(request, enteredOnMainThread: (pthread_main_np() != 0))
        }
        let first = nextTestDocument()
        var other = first
        other.rules = [AutomationRule(trigger: .daily(hour: 19, minute: 0), targetID: nextTestID,
            activatedAt: nextTestNow.addingTimeInterval(-86400))]
        _ = presenter.occurrence(for: try nextTestRequest(first, clock: clock))
        while await probe.calls == 0 { await Task.yield() }
        if cancel { _ = presenter.occurrence(for: nil) }
        else { _ = presenter.occurrence(for: try nextTestRequest(other, clock: clock)) }
        // A -> B -> A must reject A's old generation, even though its values match.
        _ = presenter.occurrence(for: try nextTestRequest(first, clock: clock))
        #expect(await probe.calls == 1)
        await probe.release(); await presenter.waitUntilIdle()
        #expect(presenter.occurrence(for: try nextTestRequest(first, clock: clock))?.ruleID == first.rules[0].id)
        #expect(await probe.calls == 2)
        #expect(await probe.maximumActive == 1)
    }

    @Test func eventBoundaryBackwardsClockAndNilDayExpiryInvalidateExactly() async throws {
        let clock = AutomationNextTestClock(nextTestNow), probe = AutomationNextTestProbe()
        let presenter = AutomationNextPresentation(clock: clock.now) { request in
            await probe.calculate(request, enteredOnMainThread: (pthread_main_np() != 0))
        }
        let document = nextTestDocument()
        _ = presenter.occurrence(for: try nextTestRequest(document, clock: clock))
        await presenter.waitUntilIdle()
        let first = try #require(presenter.occurrence(for: try nextTestRequest(document, clock: clock)))
        clock.advance(first.scheduledAt.timeIntervalSince(clock.now()))
        #expect(presenter.occurrence(for: try nextTestRequest(document, clock: clock)) == nil)
        await presenter.waitUntilIdle()
        let following = try #require(presenter.occurrence(for: try nextTestRequest(document, clock: clock)))
        #expect(following.scheduledAt > first.scheduledAt)
        clock.advance(-1)
        #expect(presenter.occurrence(for: try nextTestRequest(document, clock: clock)) == nil)
        await presenter.waitUntilIdle()
        #expect(presenter.occurrence(for: try nextTestRequest(document, clock: clock))?.scheduledAt == first.scheduledAt)
        #expect(await probe.calls == 3)

        let empty = nextTestDocument(rules: [])
        _ = presenter.occurrence(for: try nextTestRequest(empty, clock: clock))
        await presenter.waitUntilIdle()
        let initial = await probe.calls
        clock.advance(1)
        #expect(presenter.occurrence(for: try nextTestRequest(empty, clock: clock)) == nil)
        #expect(await probe.calls == initial)
        let request = try nextTestRequest(empty, clock: clock)
        clock.advance(request.dayEnd.timeIntervalSince(clock.now()))
        _ = presenter.occurrence(for: try nextTestRequest(empty, clock: clock))
        await presenter.waitUntilIdle()
        #expect(await probe.calls == initial + 1)
    }

    @Test func expiryDuringAnInFlightSearchDiscardsTheOldLocationResult() async throws {
        let clock = AutomationNextTestClock(nextTestNow), probe = AutomationNextTestProbe(holdFirst: true)
        let presenter = AutomationNextPresentation(clock: clock.now) { request in
            await probe.calculate(request, enteredOnMainThread: (pthread_main_np() != 0))
        }
        var document = nextTestDocument(rules: [AutomationRule(trigger: .solarAltitude(degrees: -0.833, direction: .falling),
            targetID: nextTestID, activatedAt: nextTestNow.addingTimeInterval(-172800))])
        document.autoUpdateLocation = true
        let state = AutomationLocationState(status: .ready, fix: AutomationLocationFix(latitude: 0, longitude: 0,
            timestamp: nextTestNow.addingTimeInterval(-AutomationLocationPolicy.maximumCacheAge + 1),
            horizontalAccuracy: 20, systemTimeZoneID: nextTestZone.identifier))
        let original = try nextTestRequest(document, clock: clock, state: state)
        #expect(original.basis.location != nil)
        _ = presenter.occurrence(for: original)
        while await probe.calls == 0 { await Task.yield() }
        clock.advance(1)
        #expect(try nextTestRequest(document, clock: clock, state: state).basis.location != nil)
        clock.advance(0.001)
        await probe.release(); await presenter.waitUntilIdle()
        let expired = try nextTestRequest(document, clock: clock, state: state)
        #expect(expired.basis.location == nil && presenter.occurrence(for: expired) == nil)
        #expect(await probe.calls == 2)
        #expect(await probe.maximumActive == 1)
    }

    @Test(arguments: [-3600.0, 21600.0]) func clockStepDuringAWorkerIsCheckedBeforePublication(delta: Double) async throws {
        let clock = AutomationNextTestClock(nextTestNow), probe = AutomationNextTestProbe(holdFirst: true)
        let presenter = AutomationNextPresentation(clock: clock.now) { request in
            await probe.calculate(request, enteredOnMainThread: (pthread_main_np() != 0))
        }
        let document = nextTestDocument()
        _ = presenter.occurrence(for: try nextTestRequest(document, clock: clock))
        while await probe.calls == 0 { await Task.yield() }
        // No new poll is supplied: completion itself must notice the clock step.
        clock.advance(delta)
        await probe.release(); await presenter.waitUntilIdle()
        let current = try nextTestRequest(document, clock: clock)
        #expect(presenter.occurrence(for: current) == current.calculate())
        #expect(await probe.calls == 2)
        #expect(await probe.maximumActive == 1)
    }

    @Test func snapshotIgnoresPresentationMetadataButValidatesTheCompleteDocument() throws {
        let clock = AutomationNextTestClock(nextTestNow)
        let document = nextTestDocument()
        var renamed = document
        renamed.revision += 1; renamed.presets[0].name = "Renamed"
        renamed.presets.append(AutomationPreset(name: "Inactive", rules: []))
        #expect(try nextTestRequest(document, clock: clock).basis == nextTestRequest(renamed, clock: clock).basis)
        renamed.presets[1].rules = document.rules
        #expect(AutomationNextRequest(document: renamed, now: clock.now(), timeZone: nextTestZone,
            locationState: nil, consumedSolarIDs: []) == nil)
    }

    @Test func optionalBoundedColdSearchDiagnostic() async throws {
        guard ProcessInfo.processInfo.environment["PHONTO_AUTOMATION_NEXT_DIAGNOSTICS"] == "1" else { return }
        var reports: [[String: Any]] = []
        for (name, count, altitude) in [("ordinary", 1, -0.833), ("unreachable", 1, 89.0), ("unreachable", 8, 89.0)] {
            let clock = AutomationNextTestClock(nextTestNow), probe = AutomationNextTestProbe()
            let rules = (0..<count).map { _ in AutomationRule(trigger: .solarAltitude(degrees: altitude, direction: .falling),
                targetID: nextTestID, activatedAt: nextTestNow.addingTimeInterval(-86400)) }
            var document = nextTestDocument(rules: rules)
            document.location = AutomationLocation(latitude: 32.88, longitude: -117.23, timeZoneIdentifier: nextTestZone.identifier)
            let request = try nextTestRequest(document, clock: clock)
            let direct = await Task.detached {
                let start = ContinuousClock.now
                let occurrence = request.calculate()
                return (start.duration(to: .now), occurrence)
            }.value
            let presenter = AutomationNextPresentation(clock: clock.now) { request in
                await probe.calculate(request, enteredOnMainThread: (pthread_main_np() != 0))
            }
            let start = ContinuousClock.now
            _ = presenter.occurrence(for: request)
            let enqueue = start.duration(to: .now)
            await presenter.waitUntilIdle()
            let completed = start.duration(to: .now)
            #expect(presenter.occurrence(for: request) == direct.1)
            let cachedStart = ContinuousClock.now
            for _ in 0..<64 {
                clock.advance(0.001)
                #expect(presenter.occurrence(for: try nextTestRequest(document, clock: clock)) == direct.1)
            }
            let cached = cachedStart.duration(to: .now)
            #expect(await probe.calls == 1)
            #expect(await probe.mainThreadCalls == 0)
            reports.append([
                "case": name, "rules": count,
                "pure_scheduler_cold_ms": nextMilliseconds(direct.0),
                "main_actor_enqueue_ms": nextMilliseconds(enqueue),
                "background_result_ready_ms": nextMilliseconds(completed),
                "cached_64_lookups_ms": nextMilliseconds(cached),
                "worker_calls": await probe.calls, "main_thread_calculations": await probe.mainThreadCalls
            ])
        }
        if let directory = ProcessInfo.processInfo.environment["PHONTO_AUTOMATION_NEXT_DIAGNOSTIC_DIRECTORY"] {
            let destination = URL(fileURLWithPath: directory).appendingPathComponent("automation-next-diagnostic.json")
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let report: [String: Any] = [
                "measurement": "Cold pure scheduler measured detached; presentation enqueue and ready-result wall time. Same scheduling results, not an FPS measurement.",
                "cases": reports
            ]
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: destination)
        }
    }
}

private func nextMilliseconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
}
