import Foundation

/// Thread-safe, bounded FIFO storage for immutable pure calculations. Missing
/// crossings are values too. Expensive computation never holds this lock.
final class BoundedSolarCache<Key: Hashable & Sendable, Value: Sendable>: @unchecked Sendable {
    struct Statistics: Sendable { let count: Int; let hits: Int; let misses: Int }
    private struct Entry { let value: Value }
    private let lock = NSLock()
    private let capacity: Int
    private var values: [Key: Entry] = [:]
    private var order: [Key] = []
    private var nextEviction = 0
    private var hits = 0
    private var misses = 0

    init(capacity: Int) { self.capacity = max(0, capacity) }

    func value(for key: Key, compute: () -> Value) -> Value {
        lock.lock()
        if let existing = values[key] {
            hits += 1
            lock.unlock()
            return existing.value
        }
        misses += 1
        lock.unlock()
        let computed = compute()
        lock.lock(); defer { lock.unlock() }
        // Concurrent cold callers may compute the same pure result. Never
        // duplicate its queue entry or evict a different live key for it.
        if let existing = values[key] { return existing.value }
        guard capacity > 0 else { return computed }
        if order.count < capacity { order.append(key) }
        else {
            values.removeValue(forKey: order[nextEviction])
            order[nextEviction] = key
            nextEviction = (nextEviction + 1) % capacity
        }
        values[key] = Entry(value: computed)
        return computed
    }

    var statistics: Statistics {
        lock.lock(); defer { lock.unlock() }
        return Statistics(count: values.count, hits: hits, misses: misses)
    }
}

struct SolarDayKey: Hashable, Sendable {
    let start: UInt64
    let end: UInt64
    let latitude: UInt64
    let longitude: UInt64
    let timeZone: String

    init(start: Double, end: Double, location: AutomationLocation) {
        self.start = start.bitPattern; self.end = end.bitPattern
        latitude = location.latitude.bitPattern; longitude = location.longitude.bitPattern
        timeZone = location.timeZoneIdentifier
    }
}

struct SolarCrossingKey: Hashable, Sendable {
    let day: SolarDayKey
    let altitude: UInt64
    let direction: String
}

struct SolarDayGeometry: Sendable {
    let knots: [Double]
    let vertical: [Double]
}

/// Pure solar data only: no rule, winner, location permission, execution or
/// persistence authority is cached. Exact doubles and real day boundaries
/// distinguish coordinate, timezone and DST changes without rounding them.
final class SolarPositionCache: Sendable {
    static let shared = SolarPositionCache()
    let days: BoundedSolarCache<SolarDayKey, SolarDayGeometry>
    let crossings: BoundedSolarCache<SolarCrossingKey, Date?>

    // Cover a previous/next annual search at one exact position, while keeping
    // bounded memory when locations change or many altitudes are requested.
    init(dayCapacity: Int = 1024, crossingCapacity: Int = 4096) {
        days = BoundedSolarCache(capacity: dayCapacity)
        crossings = BoundedSolarCache(capacity: crossingCapacity)
    }
}
