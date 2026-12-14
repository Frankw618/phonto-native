import Foundation
import Testing
@testable import PhontoCore

private func solarPositionDate(_ string: String) -> Date { ISO8601DateFormatter().date(from: string)! }
private let solarPositionCalculator = SolarPositionCalculator()

private func solarPositionDay(_ date: Date, location: AutomationLocation) throws -> DateInterval {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(location.timeZone)
    return try #require(calendar.dateInterval(of: .day, for: date))
}

@Test func solarPositionAgreesWithIndependentPublishedNOAAGeometricSamples() throws {
    // NOAA Solar Geometry Calculator output, retrieved 2026-10-18, explicitly
    // uncorrected for atmospheric refraction. That calculator labels longitude
    // positive west; the fixture below uses this API's east-positive longitude.
    // https://gml.noaa.gov/grad/antuv/SolarCalc.jsp?az=on&el=on&mu=on&sza=on
    let location = AutomationLocation(latitude: 40, longitude: -105, timeZoneIdentifier: "America/Denver")
    let samples: [(String, Double, Double, SolarDirection)] = [
        ("2026-10-17T10:00:00Z", -37.11830, 68.30081, .rising),
        ("2026-10-17T14:00:00Z", 7.87951, 109.33366, .rising),
        ("2026-10-17T19:00:00Z", 40.41990, 184.76954, .falling),
        ("2026-10-18T00:00:00Z", 2.38660, 255.43476, .falling)
    ]
    for (date, altitude, azimuth, direction) in samples {
        let result = try #require(solarPositionCalculator.position(at: solarPositionDate(date), location: location))
        #expect(abs(result.altitudeDegrees - altitude) < 0.05)
        #expect(abs(result.azimuthDegrees - azimuth) < 0.05)
        #expect(result.direction == direction)
    }
}

@Test func solarPositionAndTransitAgreeWithNRELReferenceWithoutClaimingSPAAccuracy() throws {
    // NREL/TP-560-34302, Appendix A5, October 17 2003 at 12:30:30 UTC-7.
    // Geocentric altitude 39.87392 follows its tabulated declination -9.31434
    // and hour angle 11.105900. The printed zenith includes refraction/parallax
    // and is deliberately not treated as this geometric-center altitude.
    // https://docs.nlr.gov/docs/fy08osti/34302.pdf
    let location = AutomationLocation(latitude: 39.742476, longitude: -105.1786, timeZoneIdentifier: "America/Denver")
    let date = solarPositionDate("2003-10-17T19:30:30Z")
    let position = try #require(solarPositionCalculator.position(at: date, location: location))
    #expect(abs(position.altitudeDegrees - 39.87392) < 0.03)
    #expect(abs(position.azimuthDegrees - 194.34024) < 0.03)
    #expect(position.direction == .falling)
    let noon = try #require(solarPositionCalculator.solarNoon(on: date, location: location))
    #expect(abs(noon.timeIntervalSince(solarPositionDate("2003-10-17T18:46:05Z"))) < 60)
}

@Test func solarAltitudeCrossingsSolveTheRequestedDirectionAndContinuousHeight() throws {
    let location = AutomationLocation(latitude: 32.8801, longitude: -117.234, timeZoneIdentifier: "America/Los_Angeles")
    let date = solarPositionDate("2026-10-18T12:00:00Z")
    let day = try solarPositionDay(date, location: location)
    let noon = try #require(solarPositionCalculator.solarNoon(on: date, location: location))
    var rising: [Date] = [], falling: [Date] = []
    for altitude in [-18.0, -6, 0, 6, 30] {
        for direction in SolarDirection.allCases {
            let event = try #require(solarPositionCalculator.crossing(altitudeDegrees: altitude, direction: direction,
                                                                      on: date, location: location))
            #expect(event >= day.start && event < day.end)
            let at = try #require(solarPositionCalculator.position(at: event, location: location))
            let before = try #require(solarPositionCalculator.position(at: event.addingTimeInterval(-2), location: location))
            let after = try #require(solarPositionCalculator.position(at: event.addingTimeInterval(2), location: location))
            #expect(abs(at.altitudeDegrees - altitude) < 0.0001 && at.direction == direction)
            if direction == .rising {
                #expect(before.altitudeDegrees < altitude && after.altitudeDegrees > altitude && event < noon)
                rising.append(event)
            } else {
                #expect(before.altitudeDegrees > altitude && after.altitudeDegrees < altitude && event > noon)
                falling.append(event)
            }
        }
    }
    #expect(rising == rising.sorted() && falling == falling.sorted(by: >))
}

@Test func solarCrossingsRespectDSTCalendarDaysRatherThanFixed24HourWindows() throws {
    let location = AutomationLocation(latitude: 34.0522, longitude: -118.2437, timeZoneIdentifier: "America/Los_Angeles")
    for (text, hours, offset) in [("2026-03-08T12:00:00Z", 23, -7), ("2026-11-01T12:00:00Z", 25, -8)] {
        let date = solarPositionDate(text), day = try solarPositionDay(date, location: location)
        #expect(day.duration == Double(hours * 3600))
        for direction in SolarDirection.allCases {
            let crossing = try #require(solarPositionCalculator.crossing(altitudeDegrees: 0, direction: direction,
                                                                         on: date, location: location))
            #expect(crossing >= day.start && crossing < day.end)
            #expect(location.timeZone?.secondsFromGMT(for: crossing) == offset * 3600)
        }
    }
}

@Test func solarPositionIsTimezoneIndependentButCrossingsUseTheLocationsCalendarDay() throws {
    let instant = solarPositionDate("2026-10-17T11:00:00Z")
    let island = AutomationLocation(latitude: 1.8721, longitude: -157.4278, timeZoneIdentifier: "Pacific/Kiritimati")
    var utcLocation = island; utcLocation.timeZoneIdentifier = "UTC"
    #expect(solarPositionCalculator.position(at: instant, location: island) ==
            solarPositionCalculator.position(at: instant, location: utcLocation))
    let day = try solarPositionDay(instant, location: island)
    let rising = try #require(solarPositionCalculator.crossing(altitudeDegrees: 0, direction: .rising,
                                                               on: instant, location: island))
    #expect(rising >= day.start && rising < day.end)
    var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(secondsFromGMT: 0)!
    var local = utc; local.timeZone = island.timeZone!
    #expect(utc.component(.day, from: rising) == 17 && local.component(.day, from: rising) == 18)
    let east = AutomationLocation(latitude: -16, longitude: 180, timeZoneIdentifier: "Pacific/Fiji")
    var west = east; west.longitude = -180
    let eastRise = try #require(solarPositionCalculator.crossing(altitudeDegrees: 0, direction: .rising, on: instant, location: east))
    let westRise = try #require(solarPositionCalculator.crossing(altitudeDegrees: 0, direction: .rising, on: instant, location: west))
    #expect(abs(eastRise.timeIntervalSince(westRise)) < 0.02)
}

@Test func polarDayNightHaveNoInventedHorizonEventsButTwilightCanStillCross() throws {
    let tromso = AutomationLocation(latitude: 69.6492, longitude: 18.9553, timeZoneIdentifier: "Europe/Oslo")
    for date in [solarPositionDate("2026-06-21T12:00:00Z"), solarPositionDate("2026-12-21T12:00:00Z")] {
        for direction in SolarDirection.allCases {
            #expect(solarPositionCalculator.crossing(altitudeDegrees: 0, direction: direction, on: date, location: tromso) == nil)
        }
        #expect(solarPositionCalculator.solarNoon(on: date, location: tromso) != nil)
    }
    for direction in SolarDirection.allCases {
        #expect(solarPositionCalculator.crossing(altitudeDegrees: -6, direction: direction,
            on: solarPositionDate("2026-12-21T12:00:00Z"), location: tromso) != nil)
    }
    for latitude in [-90.0, -89.9999, 89.9999, 90] {
        let pole = AutomationLocation(latitude: latitude, longitude: 0, timeZoneIdentifier: "UTC")
        let date = solarPositionDate("2026-06-21T12:00:00Z")
        let position = try #require(solarPositionCalculator.position(at: date, location: pole))
        #expect(position.altitudeDegrees.isFinite && (-90...90).contains(position.altitudeDegrees))
        #expect(position.azimuthDegrees.isFinite && (0..<360).contains(position.azimuthDegrees))
        for direction in SolarDirection.allCases {
            #expect(solarPositionCalculator.crossing(altitudeDegrees: 0, direction: direction, on: date, location: pole) == nil)
        }
    }
}

@Test func equatorialHorizonCrossingsBracketTransitAlmostSymmetrically() throws {
    let location = AutomationLocation(latitude: 0, longitude: 0, timeZoneIdentifier: "UTC")
    let date = solarPositionDate("2026-03-20T12:00:00Z")
    let rise = try #require(solarPositionCalculator.crossing(altitudeDegrees: 0, direction: .rising, on: date, location: location))
    let set = try #require(solarPositionCalculator.crossing(altitudeDegrees: 0, direction: .falling, on: date, location: location))
    let noon = try #require(solarPositionCalculator.solarNoon(on: date, location: location))
    #expect(abs(set.timeIntervalSince(rise) - 43_200) < 120)
    #expect(abs(noon.timeIntervalSince(rise) - set.timeIntervalSince(noon)) < 60)
    #expect((75...105).contains(try #require(solarPositionCalculator.position(at: rise, location: location)).azimuthDegrees))
    #expect((255...285).contains(try #require(solarPositionCalculator.position(at: set, location: location)).azimuthDegrees))
}

@Test func grazingCrossingsAreRefinedEvenWhenBothFallBetweenCoarseSamples() throws {
    let location = AutomationLocation(latitude: 70, longitude: 20, timeZoneIdentifier: "Europe/Oslo")
    let date = solarPositionDate("2026-04-01T12:00:00Z")
    let noon = try #require(solarPositionCalculator.solarNoon(on: date, location: location))
    let altitude = try #require(solarPositionCalculator.position(at: noon, location: location)).altitudeDegrees - 0.0001
    let rise = try #require(solarPositionCalculator.crossing(altitudeDegrees: altitude, direction: .rising, on: date, location: location))
    let set = try #require(solarPositionCalculator.crossing(altitudeDegrees: altitude, direction: .falling, on: date, location: location))
    #expect(rise < set && set.timeIntervalSince(rise) < 600)
    for event in [rise, set] {
        #expect(abs(try #require(solarPositionCalculator.position(at: event, location: location)).altitudeDegrees - altitude) < 0.0001)
    }
}

@Test func crossingAtLocalDayStartBelongsToThatDayAndExtremeThresholdsDoNotInventEvents() throws {
    let location = AutomationLocation(latitude: 0, longitude: 90, timeZoneIdentifier: "UTC")
    let midnight = solarPositionDate("2026-03-21T00:00:00Z")
    let position = try #require(solarPositionCalculator.position(at: midnight, location: location))
    let event = try #require(solarPositionCalculator.crossing(altitudeDegrees: position.altitudeDegrees,
        direction: position.direction, on: midnight, location: location))
    #expect(abs(event.timeIntervalSince(midnight)) < 0.01)
    for altitude in [-90.0, 90, -91, 91, .nan, .infinity, -.infinity] {
        for direction in SolarDirection.allCases {
            #expect(solarPositionCalculator.crossing(altitudeDegrees: altitude, direction: direction, on: midnight, location: location) == nil)
        }
    }
}

@Test func solarPositionRejectsInvalidLocationsAndUnboundedDatesBeforeCalendarWork() {
    let date = solarPositionDate("2026-10-18T12:00:00Z")
    let valid = AutomationLocation(latitude: 40, longitude: -105, timeZoneIdentifier: "UTC")
    for location in [AutomationLocation(latitude: .nan, longitude: 0, timeZoneIdentifier: "UTC"),
                     AutomationLocation(latitude: 91, longitude: 0, timeZoneIdentifier: "UTC"),
                     AutomationLocation(latitude: 0, longitude: 181, timeZoneIdentifier: "UTC"),
                     AutomationLocation(latitude: 0, longitude: 0, timeZoneIdentifier: "Not/AZone")] {
        #expect(solarPositionCalculator.position(at: date, location: location) == nil)
        #expect(solarPositionCalculator.solarNoon(on: date, location: location) == nil)
        #expect(solarPositionCalculator.crossing(altitudeDegrees: 0, direction: .rising, on: date, location: location) == nil)
    }
    for date in [Date(timeIntervalSince1970: .nan), Date(timeIntervalSince1970: .infinity),
                 Date.distantPast, Date.distantFuture] {
        #expect(solarPositionCalculator.position(at: date, location: valid) == nil)
        #expect(solarPositionCalculator.solarNoon(on: date, location: valid) == nil)
        #expect(solarPositionCalculator.crossing(altitudeDegrees: 0, direction: .falling, on: date, location: valid) == nil)
    }
}

@Test(.timeLimit(.minutes(1))) func solarAltitudeAnnualNoEventSearchIsBoundedWithoutMinuteSampling() {
    let location = AutomationLocation(latitude: 70, longitude: 20, timeZoneIdentifier: "Europe/Oslo")
    let start = solarPositionDate("2026-01-01T12:00:00Z")
    for day in 0..<370 {
        #expect(solarPositionCalculator.crossing(altitudeDegrees: 89, direction: .rising,
            on: start.addingTimeInterval(Double(day) * 86_400), location: location) == nil)
    }
}
