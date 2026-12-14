import Foundation
import Testing
@testable import PhontoCore

@MainActor private final class LifetimeLocationDriver: AutomationLocationDriver {
    var authorization: AutomationLocationAuthorization = .authorized
    var eventHandler: ((AutomationLocationDriverEvent) -> Void)?
    var updateOnRequest: AutomationLocationUpdate?
    var locationRequests = 0
    var authorizationRequests = 0
    let didStop: (Bool) -> Void
    init(didStop: @escaping (Bool) -> Void) { self.didStop = didStop }
    func requestAuthorization() { authorizationRequests += 1 }
    func requestLocation() {
        locationRequests += 1
        if let updateOnRequest { eventHandler?(.update(updateOnRequest)) }
    }
    func stop() { didStop(eventHandler == nil) }
}

private final class WeakLocationDriver {
    weak var value: LifetimeLocationDriver?
    init(_ value: LifetimeLocationDriver) { self.value = value }
}

@MainActor private func waitForLocationLifetime(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition() {
        guard ContinuousClock.now < deadline else {
            throw BackendFailure(code: "test_timeout", message: "The synthetic location lifecycle did not finish.")
        }
        await Task.yield()
    }
}

private func lifetimeLocationFix(at date: Date) -> AutomationLocationFix {
    AutomationLocationFix(latitude: 12, longitude: 34, timestamp: date,
        horizontalAccuracy: 100, systemTimeZoneID: "Etc/UTC")
}

@Test(.timeLimit(.minutes(1)), arguments: ["success", "failure", "denied", "timeout"])
@MainActor func nativeLocationLifetimeRepeatedTerminalRequestsReleaseEveryDriver(outcome: String) async throws {
    let now = Date(timeIntervalSince1970: 1_792_195_200)
    var drivers: [WeakLocationDriver] = []
    var stops = 0, clearedBeforeStop = 0
    var provider: SystemAutomationLocationProvider? = SystemAutomationLocationProvider(makeDriver: {
        let driver = LifetimeLocationDriver { cleared in
            stops += 1
            if cleared { clearedBeforeStop += 1 }
        }
        driver.updateOnRequest = switch outcome {
        case "success": .fix(lifetimeLocationFix(at: now))
        case "failure": .failed("Synthetic acquisition failure")
        case "denied": .denied
        default: nil
        }
        drivers.append(WeakLocationDriver(driver))
        return driver
    }, now: { now }, timeout: .milliseconds(2))
    weak let releasedProvider = provider
    for _ in 0..<200 {
        let result = await provider!.request(allowAuthorizationPrompt: false)
        switch (outcome, result) {
        case ("success", .fix), ("failure", .failed), ("denied", .denied), ("timeout", .failed): break
        default: Issue.record("The repeated request returned the wrong terminal outcome")
        }
        try await waitForLocationLifetime { drivers.last?.value == nil }
    }
    provider = nil
    try await waitForLocationLifetime { releasedProvider == nil }
    #expect(drivers.count == 200 && drivers.allSatisfy { $0.value == nil })
    #expect(stops == 200 && clearedBeforeStop == 200)
}

@Test(.timeLimit(.minutes(1)), arguments: ["provider", "caller", "pending-sample-retry"])
@MainActor func nativeLocationLifetimeRepeatedCancellationDrainsDriversAndTimers(kind: String) async throws {
    let now = Date(timeIntervalSince1970: 1_792_195_200)
    var drivers: [WeakLocationDriver] = []
    var stops = 0
    var provider: SystemAutomationLocationProvider? = SystemAutomationLocationProvider(makeDriver: {
        let driver = LifetimeLocationDriver { cleared in #expect(cleared); stops += 1 }
        if kind == "pending-sample-retry" {
            driver.updateOnRequest = .fix(lifetimeLocationFix(at: now.addingTimeInterval(-1)))
        }
        drivers.append(WeakLocationDriver(driver))
        return driver
    }, now: { now }, timeout: .seconds(10))
    weak let releasedProvider = provider
    for iteration in 1...200 {
        let current = try #require(provider)
        let request = Task {
            kind == "pending-sample-retry"
                ? await current.requestNewSample(after: now)
                : await current.request(allowAuthorizationPrompt: false)
        }
        try await waitForLocationLifetime { drivers.count == iteration && drivers.last?.value?.locationRequests == 1 }
        if kind == "caller" { request.cancel() } else { current.cancel() }
        if case .failed = await request.value {} else { Issue.record("Cancellation did not finish the caller") }
        try await waitForLocationLifetime { drivers.last?.value == nil }
    }
    provider = nil
    try await waitForLocationLifetime { releasedProvider == nil }
    #expect(drivers.count == 200 && drivers.allSatisfy { $0.value == nil } && stops == 200)
}

@Test(.timeLimit(.minutes(1))) @MainActor
func nativeLocationLifetimeConcurrentWaitersReleaseTheSharedDriverAfterTheLastResult() async throws {
    let now = Date(timeIntervalSince1970: 1_792_195_200)
    var drivers: [WeakLocationDriver] = []
    var stops = 0
    var provider: SystemAutomationLocationProvider? = SystemAutomationLocationProvider(makeDriver: {
        let driver = LifetimeLocationDriver { cleared in #expect(cleared); stops += 1 }
        drivers.append(WeakLocationDriver(driver))
        return driver
    }, now: { now }, timeout: .seconds(10))
    weak let releasedProvider = provider
    for iteration in 1...100 {
        let current = try #require(provider)
        var firstEntered = false, secondEntered = false
        let first = Task { firstEntered = true; return await current.request(allowAuthorizationPrompt: false) }
        let second = Task { secondEntered = true; return await current.request(allowAuthorizationPrompt: false) }
        try await waitForLocationLifetime {
            firstEntered && secondEntered && drivers.count == iteration && drivers.last?.value?.locationRequests == 1
        }
        first.cancel()
        if case .failed = await first.value {} else { Issue.record("The cancelled waiter did not finish") }
        #expect(stops == iteration - 1 && drivers.last?.value != nil)
        drivers.last?.value?.eventHandler?(.update(.fix(lifetimeLocationFix(at: now))))
        #expect(await second.value == .fix(lifetimeLocationFix(at: now)))
        try await waitForLocationLifetime { drivers.last?.value == nil }
    }
    provider = nil
    try await waitForLocationLifetime { releasedProvider == nil }
    #expect(drivers.count == 100 && drivers.allSatisfy { $0.value == nil } && stops == 100)
}
