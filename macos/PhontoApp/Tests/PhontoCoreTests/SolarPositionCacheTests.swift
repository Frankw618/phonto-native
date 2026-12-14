import Foundation
import Testing
@testable import PhontoCore

private func cacheDate(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }

@Test func solarCacheMatchesUncachedCrossingsAcrossDSTPolarAndDayChanges() {
    let cache = SolarPositionCache(dayCapacity: 8, crossingCapacity: 32)
    let cached = SolarPositionCalculator(cache: cache)
    let reference = SolarPositionCalculator(cache: nil)
    let locations = [
        AutomationLocation(latitude: 32.88, longitude: -117.23, timeZoneIdentifier: "America/Los_Angeles"),
        AutomationLocation(latitude: 78.22, longitude: 15.65, timeZoneIdentifier: "Arctic/Longyearbyen"),
        AutomationLocation(latitude: -33.87, longitude: 151.21, timeZoneIdentifier: "Australia/Sydney")
    ]
    for text in ["2026-03-08T12:00:00Z", "2026-06-21T12:00:00Z", "2026-11-01T12:00:00Z"] {
        let date = cacheDate(text)
        for location in locations {
            for degrees in [-18.0, -0.833, 30, 89] {
                for direction in SolarDirection.allCases {
                    let expected = reference.crossing(altitudeDegrees: degrees, direction: direction, on: date, location: location)
                    let first = cached.crossing(altitudeDegrees: degrees, direction: direction, on: date, location: location)
                    let again = cached.crossing(altitudeDegrees: degrees, direction: direction, on: date, location: location)
                    #expect(first == expected && again == expected)
                    #expect(cache.days.statistics.count <= 8 && cache.crossings.statistics.count <= 32)
                }
            }
        }
    }
}

@Test func solarCacheRetainsNegativeAnnualResultsAndSharesDayGeometry() {
    let cache = SolarPositionCache(dayCapacity: 512, crossingCapacity: 1024)
    let calculator = SolarPositionCalculator(cache: cache)
    let location = AutomationLocation(latitude: 32.88, longitude: -117.23, timeZoneIdentifier: "America/Los_Angeles")
    let first = cacheDate("2026-01-01T12:00:00Z")
    let days = (0...370).map { first.addingTimeInterval(Double($0) * 86400) }
    for date in days {
        #expect(calculator.crossing(altitudeDegrees: 89, direction: .falling, on: date, location: location) == nil)
    }
    #expect(cache.days.statistics.misses == 371 && cache.crossings.statistics.misses == 371)
    for date in days {
        #expect(calculator.crossing(altitudeDegrees: 89, direction: .falling, on: date, location: location) == nil)
    }
    #expect(cache.days.statistics.misses == 371 && cache.crossings.statistics.misses == 371)
    #expect(cache.crossings.statistics.hits == 371)
    _ = calculator.crossing(altitudeDegrees: 0, direction: .rising, on: first, location: location)
    #expect(cache.days.statistics.misses == 371 && cache.days.statistics.hits == 1)
}

@Test func solarCacheUsesExactPhysicalInputsAndIgnoresOnlyPresentationMetadata() {
    let cache = SolarPositionCache()
    let calculator = SolarPositionCalculator(cache: cache)
    let date = cacheDate("2026-10-21T12:00:00Z")
    let location = AutomationLocation(latitude: 32.88, longitude: -117.23, timeZoneIdentifier: "America/Los_Angeles")
    _ = calculator.crossing(altitudeDegrees: 0, direction: .rising, on: date, location: location)
    var label = location; label.label = "New label"; label.capturedAt = date; label.source = .manual
    _ = calculator.crossing(altitudeDegrees: 0, direction: .rising, on: date, location: label)
    #expect(cache.crossings.statistics.misses == 1 && cache.crossings.statistics.hits == 1)
    var latitude = location; latitude.latitude = latitude.latitude.nextUp
    var longitude = location; longitude.longitude = longitude.longitude.nextUp
    var zone = location; zone.timeZoneIdentifier = "Etc/UTC"
    for changed in [latitude, longitude, zone] {
        _ = calculator.crossing(altitudeDegrees: 0, direction: .rising, on: date, location: changed)
    }
    _ = calculator.crossing(altitudeDegrees: Double.zero.nextUp, direction: .rising, on: date, location: location)
    _ = calculator.crossing(altitudeDegrees: 0, direction: .falling, on: date, location: location)
    _ = calculator.crossing(altitudeDegrees: 0, direction: .rising, on: date.addingTimeInterval(86400), location: location)
    #expect(cache.crossings.statistics.misses == 7)
}

@Test func solarDayCacheReusesBothAnnualDirectionsAfterCrossingEviction() {
    let cache = SolarPositionCache(dayCapacity: 1024, crossingCapacity: 1)
    let calculator = SolarPositionCalculator(cache: cache)
    let location = AutomationLocation(latitude: 32.88, longitude: -117.23, timeZoneIdentifier: "America/Los_Angeles")
    let anchor = cacheDate("2026-10-21T12:00:00Z")
    let days = (-370...370).map { anchor.addingTimeInterval(Double($0) * 86400) }
    for _ in 0..<2 {
        for date in days {
            #expect(calculator.crossing(altitudeDegrees: 89, direction: .falling, on: date, location: location) == nil)
        }
    }
    #expect(cache.days.statistics.count == 741 && cache.days.statistics.misses == 741)
    #expect(cache.days.statistics.hits == 741 && cache.crossings.statistics.count == 1)
}

@Test func solarCacheBoundsCapacityAndDoesNotHoldItsLockDuringComputation() {
    let cache = BoundedSolarCache<Int, Int?>(capacity: 2)
    let result = cache.value(for: 0) { cache.value(for: 1) { nil } }
    #expect(result == nil && cache.statistics.count == 2)
    #expect(cache.value(for: 0) { Issue.record("Negative result was not cached"); return 1 } == nil)
    for key in 2..<50 { _ = cache.value(for: key) { key }; #expect(cache.statistics.count <= 2) }
    let misses = cache.statistics.misses
    #expect(cache.value(for: 0) { 99 } == 99 && cache.statistics.misses == misses + 1)
    let disabled = BoundedSolarCache<Int, Int>(capacity: 0)
    _ = disabled.value(for: 0) { 1 }; _ = disabled.value(for: 0) { 2 }
    #expect(disabled.statistics.count == 0 && disabled.statistics.misses == 2)
}

@Test func solarCacheConcurrentColdCallsKeepOneBoundedEntry() async {
    let cache = BoundedSolarCache<Int, Int?>(capacity: 2)
    let entered = DispatchGroup()
    entered.enter(); entered.enter()
    await withTaskGroup(of: (Int?, Bool).self) { group in
        for _ in 0..<2 {
            group.addTask {
                await withCheckedContinuation { completion in
                    // A blocking barrier belongs on dispatch workers, not the
                    // cooperative executor. Neither cold result may publish
                    // before both computations have entered outside the lock.
                    DispatchQueue.global().async {
                        var overlapped = false
                        let result = cache.value(for: 0) {
                            entered.leave()
                            overlapped = entered.wait(timeout: .now() + 3) == .success
                            return nil
                        }
                        completion.resume(returning: (result, overlapped))
                    }
                }
            }
        }
        for await (result, overlapped) in group { #expect(result == nil && overlapped) }
    }
    #expect(cache.statistics.count == 1 && cache.statistics.misses == 2)
    #expect(cache.value(for: 1) { 1 } == 1)
    #expect(cache.value(for: 0) { 99 } == nil)
    #expect(cache.value(for: 1) { 99 } == 1)
    #expect(cache.statistics.count == 2 && cache.statistics.misses == 3)
}
