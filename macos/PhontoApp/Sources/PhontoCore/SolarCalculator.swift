import CoreLocation
import Foundation
import Solar

public struct SolarDayEvents: Sendable, Equatable {
    public let sunrise: Date?
    public let sunset: Date?
    public init(sunrise: Date?, sunset: Date?) { self.sunrise = sunrise; self.sunset = sunset }
}

/// A local-calendar-day adapter around the reviewed, offline Solar 4.0.1 package.
/// The upstream API anchors its calculations to UTC dates, not the location's day.
public struct SolarCalculator: Sendable {
    public init() {}

    public func events(on date: Date, location: AutomationLocation) -> SolarDayEvents {
        guard location.isValid, let timeZone = location.timeZone else {
            return SolarDayEvents(sunrise: nil, sunset: nil)
        }
        var localCalendar = Calendar(identifier: .gregorian)
        localCalendar.timeZone = timeZone
        guard let localDay = localCalendar.dateInterval(of: .day, for: date) else {
            return SolarDayEvents(sunrise: nil, sunset: nil)
        }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let utcStart = utc.startOfDay(for: localDay.start)
        var rises = Set<Date>()
        var sets = Set<Date>()
        // A location day may span two UTC dates. Adjacent anchors also cover
        // upstream sunrise/sunset rollover at east/west longitudes and the date line.
        for offset in -2...3 {
            guard let day = utc.date(byAdding: .day, value: offset, to: utcStart),
                  let noon = utc.date(byAdding: .hour, value: 12, to: day),
                  let solar = Solar(for: noon, coordinate: CLLocationCoordinate2D(
                    latitude: location.latitude, longitude: location.longitude)) else { continue }
            if let sunrise = solar.sunrise, sunrise >= localDay.start, sunrise < localDay.end {
                rises.insert(sunrise)
            }
            if let sunset = solar.sunset, sunset >= localDay.start, sunset < localDay.end {
                sets.insert(sunset)
            }
        }
        // No event is a valid result during polar day/night. Never invent a time
        // from isDaytime, which is not part of this adapter's contract.
        return SolarDayEvents(sunrise: rises.min(), sunset: sets.min())
    }

}
