import Foundation
import Testing
@testable import PhontoCore

@MainActor private final class FixtureLocationDriver: AutomationLocationDriver {
    var authorization: AutomationLocationAuthorization
    var eventHandler: ((AutomationLocationDriverEvent) -> Void)?
    var authorizationRequests = 0
    var locationRequests = 0
    var stops = 0
    var onLocationRequest: (() -> Void)?
    init(_ authorization: AutomationLocationAuthorization) { self.authorization = authorization }
    func requestAuthorization() { authorizationRequests += 1 }
    func requestLocation() { locationRequests += 1; onLocationRequest?() }
    func stop() { stops += 1 }
}


@MainActor private func waitForNativeLocationDriver(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition() {
        guard ContinuousClock.now < deadline else {
            throw BackendFailure(code: "test_timeout", message: "The fixture location driver did not reach its expected state.")
        }
        try await Task.sleep(for: .milliseconds(1))
    }
}

private func nativeLocationFix(at date: Date) -> AutomationLocationFix {
    AutomationLocationFix(latitude: 12, longitude: 34, timestamp: date,
        horizontalAccuracy: 2000, systemTimeZoneID: "Etc/UTC")
}

@Test @MainActor func nativeLocationConstructionDoesNotTouchLocationServices() {
    var constructions = 0
    let provider = SystemAutomationLocationProvider(makeDriver: {
        constructions += 1; return FixtureLocationDriver(.notDetermined)
    }, now: Date.init, timeout: .seconds(1))
    #expect(provider.authorization == .notDetermined && constructions == 0)
    provider.cancel()
    #expect(constructions == 0)
}

@Test @MainActor func nativeLocationAgentNeverRequestsAuthorization() async {
    for authorization in [AutomationLocationAuthorization.notDetermined, .denied, .restricted, .unavailable] {
        let driver = FixtureLocationDriver(authorization)
        let provider = SystemAutomationLocationProvider(makeDriver: { driver }, now: Date.init, timeout: .seconds(1),
            initialAuthorizationTimeout: .milliseconds(1))
        let result = await provider.request(allowAuthorizationPrompt: false)
        #expect(driver.authorizationRequests == 0 && driver.locationRequests == 0)
        switch result {
        case .denied, .unavailable: break
        default: Issue.record("An agent must fail without an authorization prompt")
        }
    }
}

@Test @MainActor func nativeLocationForegroundPermissionAndConcurrentRequestsShareOneFix() async throws {
    let now = Date(), driver = FixtureLocationDriver(.notDetermined)
    let provider = SystemAutomationLocationProvider(makeDriver: { driver }, now: { now }, timeout: .seconds(1))
    var firstEntered = false, secondEntered = false
    let first = Task { firstEntered = true; return await provider.request(allowAuthorizationPrompt: true) }
    let second = Task { secondEntered = true; return await provider.request(allowAuthorizationPrompt: true) }
    defer { first.cancel(); second.cancel(); provider.cancel() }
    try await waitForNativeLocationDriver { firstEntered && secondEntered && driver.eventHandler != nil }
    driver.eventHandler?(.authorization(.notDetermined))
    #expect(driver.authorizationRequests == 1 && driver.locationRequests == 0)
    driver.authorization = .authorized
    driver.eventHandler?(.authorization(.authorized))
    driver.eventHandler?(.authorization(.authorized))
    #expect(driver.locationRequests == 1)
    driver.eventHandler?(.update(.fix(nativeLocationFix(at: now))))
    #expect(await first.value == .fix(nativeLocationFix(at: now)))
    #expect(await second.value == .fix(nativeLocationFix(at: now)))
    #expect(driver.stops == 1)
}

@Test @MainActor func nativeLocationRejectsStaleOrInvalidFixes() async throws {
    let now = Date()
    for fix in [nativeLocationFix(at: now.addingTimeInterval(-301)),
                nativeLocationFix(at: now.addingTimeInterval(31)),
                AutomationLocationFix(latitude: 12, longitude: 34, timestamp: now,
                    horizontalAccuracy: -1, systemTimeZoneID: "Etc/UTC")] {
        let driver = FixtureLocationDriver(.authorized)
        let provider = SystemAutomationLocationProvider(makeDriver: { driver }, now: { now }, timeout: .seconds(1))
        let task = Task { await provider.request(allowAuthorizationPrompt: false) }
        defer { task.cancel(); provider.cancel() }
        try await waitForNativeLocationDriver { driver.locationRequests == 1 }
        driver.eventHandler?(.update(.fix(fix)))
        if case .failed = await task.value {} else { Issue.record("An invalid fix was accepted") }
    }
}

@Test @MainActor func nativeLocationCancellationIgnoresOldCallbacksAndAllowsANewRequest() async throws {
    let now = Date(), old = FixtureLocationDriver(.authorized), fresh = FixtureLocationDriver(.authorized)
    var builds = 0
    let provider = SystemAutomationLocationProvider(makeDriver: {
        builds += 1; return builds == 1 ? old : fresh
    }, now: { now }, timeout: .seconds(1))
    let first = Task { await provider.request(allowAuthorizationPrompt: false) }
    defer { first.cancel(); provider.cancel() }
    try await waitForNativeLocationDriver { old.locationRequests == 1 }
    let lateCallback = old.eventHandler
    provider.cancel()
    if case .failed = await first.value {} else { Issue.record("Cancelled request remained active") }
    let second = Task { await provider.request(allowAuthorizationPrompt: false) }
    defer { second.cancel() }
    try await waitForNativeLocationDriver { fresh.locationRequests == 1 }
    lateCallback?(.update(.denied))
    #expect(fresh.stops == 0)
    fresh.eventHandler?(.update(.fix(nativeLocationFix(at: now))))
    #expect(await second.value == .fix(nativeLocationFix(at: now)))
}

@Test @MainActor func nativeLocationTimeoutStopsTheDriver() async {
    let driver = FixtureLocationDriver(.authorized)
    let provider = SystemAutomationLocationProvider(makeDriver: { driver }, now: Date.init, timeout: .milliseconds(1))
    if case .failed = await provider.request(allowAuthorizationPrompt: false) {} else { Issue.record("Timeout did not fail") }
    #expect(driver.stops == 1)
}

@Test @MainActor func nativeLocationOneCancelledWaiterDoesNotCancelAnother() async throws {
    let now = Date(), driver = FixtureLocationDriver(.authorized)
    let provider = SystemAutomationLocationProvider(makeDriver: { driver }, now: { now }, timeout: .seconds(1))
    var firstEntered = false, secondEntered = false
    let first = Task { firstEntered = true; return await provider.request(allowAuthorizationPrompt: false) }
    let second = Task { secondEntered = true; return await provider.request(allowAuthorizationPrompt: false) }
    defer { first.cancel(); second.cancel(); provider.cancel() }
    try await waitForNativeLocationDriver { firstEntered && secondEntered && driver.locationRequests == 1 }
    first.cancel()
    if case .failed = await first.value {} else { Issue.record("Cancelled caller did not finish") }
    #expect(driver.stops == 0 && driver.locationRequests == 1)
    driver.eventHandler?(.update(.fix(nativeLocationFix(at: now))))
    #expect(await second.value == .fix(nativeLocationFix(at: now)))
}


@Test @MainActor func nativeLocationWaitsForInitialAuthorizationWithoutPrompting() async throws {
    let now = Date(), driver = FixtureLocationDriver(.notDetermined)
    let provider = SystemAutomationLocationProvider(makeDriver: { driver }, now: { now }, timeout: .seconds(1),
        initialAuthorizationTimeout: .seconds(1))
    let task = Task { await provider.request(allowAuthorizationPrompt: false) }
    defer { task.cancel(); provider.cancel() }
    try await waitForNativeLocationDriver { driver.eventHandler != nil }
    #expect(driver.stops == 0 && driver.authorizationRequests == 0 && driver.locationRequests == 0)
    driver.authorization = .authorized
    driver.eventHandler?(.authorization(.authorized))
    #expect(driver.locationRequests == 1)
    driver.eventHandler?(.update(.fix(nativeLocationFix(at: now))))
    #expect(await task.value == .fix(nativeLocationFix(at: now)))
}

@Test @MainActor func nativeLocationConsentWaitDoesNotConsumeAcquisitionTimeout() async throws {
    let now = Date(), driver = FixtureLocationDriver(.notDetermined)
    let provider = SystemAutomationLocationProvider(makeDriver: { driver }, now: { now }, timeout: .milliseconds(20),
        authorizationTimeout: .seconds(1), initialAuthorizationTimeout: .milliseconds(1))
    let task = Task { await provider.request(allowAuthorizationPrompt: true) }
    defer { task.cancel(); provider.cancel() }
    try await waitForNativeLocationDriver { driver.authorizationRequests == 1 }
    // Measure unanswered consent from the actual prompt request, not from
    // enqueueing a task that may be delayed by other MainActor test work.
    let consentStarted = ContinuousClock.now
    try await Task.sleep(for: .milliseconds(60))
    #expect(consentStarted.duration(to: .now) > .milliseconds(20))
    #expect(driver.authorizationRequests == 1 && driver.stops == 0)
    driver.eventHandler?(.update(.denied))
    #expect(driver.stops == 0)
    driver.authorization = .authorized
    driver.eventHandler?(.authorization(.authorized))
    driver.eventHandler?(.update(.fix(nativeLocationFix(at: now))))
    #expect(await task.value == .fix(nativeLocationFix(at: now)))
}

@Test @MainActor func nativeLocationDiagnosticDoesNotFinishOnRecentCachedSample() async throws {
    let baseline = Date(), driver = FixtureLocationDriver(.authorized)
    let provider = SystemAutomationLocationProvider(makeDriver: { driver }, now: { baseline.addingTimeInterval(1) }, timeout: .seconds(1))
    let task = Task { await provider.requestNewSample(after: baseline) }
    defer { task.cancel(); provider.cancel() }
    try await waitForNativeLocationDriver { driver.locationRequests == 1 }
    driver.eventHandler?(.update(.fix(nativeLocationFix(at: baseline.addingTimeInterval(-1)))))
    #expect(driver.stops == 0)
    let fresh = nativeLocationFix(at: baseline.addingTimeInterval(0.5))
    driver.eventHandler?(.update(.fix(fresh)))
    #expect(await task.value == .fix(fresh))
    #expect(driver.stops == 1 && driver.authorizationRequests == 0)
}

@Test @MainActor func nativeLocationDiagnosticReturnsCachedEvidenceAtBoundedDeadline() async throws {
    let baseline = Date(), driver = FixtureLocationDriver(.authorized)
    let provider = SystemAutomationLocationProvider(makeDriver: { driver }, now: { baseline }, timeout: .milliseconds(30))
    let cached = nativeLocationFix(at: baseline.addingTimeInterval(-1))
    // Deliver the cache synchronously at acquisition start, so this test's
    // intentionally short deadline cannot beat the fixture setup under load.
    driver.onLocationRequest = { driver.eventHandler?(.update(.fix(cached))) }
    defer { driver.onLocationRequest = nil; provider.cancel() }
    #expect(await provider.requestNewSample(after: baseline) == .fix(cached))
    #expect(driver.stops == 1)
}

@Test @MainActor func nativeLocationDiagnosticWaitsPastAnExpiredInitialCache() async throws {
    let baseline = Date(), driver = FixtureLocationDriver(.authorized)
    let provider = SystemAutomationLocationProvider(makeDriver: { driver }, now: { baseline.addingTimeInterval(1) }, timeout: .seconds(1))
    let task = Task { await provider.requestNewSample(after: baseline) }
    defer { task.cancel(); provider.cancel() }
    try await waitForNativeLocationDriver { driver.locationRequests == 1 }
    driver.eventHandler?(.update(.fix(nativeLocationFix(at: baseline.addingTimeInterval(-600)))))
    #expect(driver.stops == 0)
    let fresh = nativeLocationFix(at: baseline.addingTimeInterval(0.5))
    driver.eventHandler?(.update(.fix(fresh)))
    #expect(await task.value == .fix(fresh))
}
