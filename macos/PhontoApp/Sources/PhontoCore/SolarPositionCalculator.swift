import Foundation

public enum SolarDirection: String, Codable, CaseIterable, Sendable {
    case rising, falling
}

public struct SolarPosition: Equatable, Sendable {
    public let altitudeDegrees: Double
    /// Clockwise from north, in 0..<360. At a zenith/nadir singularity this is 0.
    public let azimuthDegrees: Double
    public let direction: SolarDirection

    public init(altitudeDegrees: Double, azimuthDegrees: Double, direction: SolarDirection) {
        self.altitudeDegrees = altitudeDegrees
        self.azimuthDegrees = azimuthDegrees
        self.direction = direction
    }
}

/// Offline geometric solar-center position, using the NOAA/Meeus equations:
/// https://gml.noaa.gov/grad/solcalc/main.js
/// https://gml.noaa.gov/grad/solcalc/calcdetails.html
/// https://gml.noaa.gov/grad/solcalc/solareqns.PDF
///
/// This is a wallpaper timing model, not an observed sunrise or precision SPA.
/// It omits atmospheric refraction, terrain, observer elevation, solar parallax,
/// and UT1/TT corrections. UTC dates in 1800...2100 are supported; NOAA describes
/// this as its best-approximation era. Location timezone selects calendar days,
/// never the physical position. Sunrise/sunset timeline markers use SolarCalculator.
public struct SolarPositionCalculator: Sendable {
    private static let firstSupportedSecond: TimeInterval = -5_364_662_400 // 1800-01-01 UTC
    private static let endSupportedSecond: TimeInterval = 4_133_980_800 // 2101-01-01 UTC
    private static let radians = Double.pi / 180
    private let cache: SolarPositionCache?
    public init() { cache = .shared }
    init(cache: SolarPositionCache?) { self.cache = cache }

    public func position(at date: Date, location: AutomationLocation) -> SolarPosition? {
        guard valid(date, location: location) else { return nil }
        let seconds = date.timeIntervalSince1970
        let value = coordinates(seconds, location: location)
        let slope = verticalSlope(seconds, location: location)
        return SolarPosition(altitudeDegrees: asin(clamp(value.vertical)) / Self.radians,
                             azimuthDegrees: value.azimuth,
                             direction: slope > 0 ? .rising : .falling)
    }

    /// Earliest strict crossing in the location's half-open local day. Tangent
    /// contact is not both a rise and a fall. No crossing is normal in polar
    /// day/night or when the requested altitude is outside that day's path.
    public func crossing(altitudeDegrees: Double, direction: SolarDirection,
                         on date: Date, location: AutomationLocation) -> Date? {
        guard altitudeDegrees.isFinite, (-90...90).contains(altitudeDegrees),
              abs(altitudeDegrees) < 90, let day = localDay(on: date, location: location) else { return nil }
        let start = day.start.timeIntervalSince1970, end = day.end.timeIntervalSince1970
        let key = SolarDayKey(start: start, end: end, location: location)
        let calculate = {
            let geometry: SolarDayGeometry
            if let cache {
                geometry = cache.days.value(for: key) { dayGeometry(start: start, end: end, location: location) }
            } else { geometry = dayGeometry(start: start, end: end, location: location) }
            return findCrossing(altitudeDegrees: altitudeDegrees, direction: direction,
                start: start, end: end, location: location, geometry: geometry)
        }
        if let cache {
            return cache.crossings.value(for: SolarCrossingKey(day: key, altitude: altitudeDegrees.bitPattern,
                direction: direction.rawValue), compute: calculate)
        }
        return calculate()
    }

    private func dayGeometry(start: Double, end: Double, location: AutomationLocation) -> SolarDayGeometry {
        let slope: (Double) -> Double = { verticalSlope($0, location: location) }
        // A two-hour grid brackets the smooth daily slope. Refine the slope's
        // own peaks as well: near polar grazing, two altitude extrema can occur
        // within one grid cell even though the endpoint slopes have one sign.
        let count = max(1, Int(ceil((end - start) / 7_200)))
        let step = (end - start) / Double(count)
        let coarse = (-1...(count + 1)).map { start + Double($0) * step }
        let sampledSlopes = coarse.map(slope)
        var slopePoints = Array(coarse[1...count + 1])
        for index in 1..<(coarse.count - 1) {
            let a = sampledSlopes[index - 1], b = sampledSlopes[index], c = sampledSlopes[index + 1]
            if (b > a && b >= c) || (b < a && b <= c) {
                let peakTime = extremum(in: coarse[index - 1]...coarse[index + 1],
                                       maximize: b > a, function: slope)
                if peakTime > start && peakTime < end { slopePoints.append(peakTime) }
            }
        }
        slopePoints.sort()
        var knots = Array(coarse[1...count + 1])
        for index in 0..<(slopePoints.count - 1) {
            let a = slopePoints[index], b = slopePoints[index + 1]
            let fa = slope(a), fb = slope(b)
            if fa == 0 { knots.append(a) }
            if (fa < 0 && fb > 0) || (fa > 0 && fb < 0) {
                knots.append(root(in: a...b, function: slope))
            }
        }
        knots.sort()
        return SolarDayGeometry(knots: knots, vertical: knots.map { coordinates($0, location: location).vertical })
    }

    private func findCrossing(altitudeDegrees: Double, direction: SolarDirection,
                              start: Double, end: Double, location: AutomationLocation,
                              geometry: SolarDayGeometry) -> Date? {
        let target = sin(altitudeDegrees * Self.radians)
        let vertical: (Double) -> Double = { coordinates($0, location: location).vertical }
        let knots = geometry.knots
        let residual: (Double) -> Double = { vertical($0) - target }
        let isCrossing: (Double) -> Bool = { instant in
            let before = residual(instant - 0.05), after = residual(instant + 0.05)
            return direction == .rising ? before < 0 && after > 0 : before > 0 && after < 0
        }
        if abs(geometry.vertical[0] - target) < 1e-14, supported(start), isCrossing(start) { return Date(timeIntervalSince1970: start) }
        for index in 0..<(knots.count - 1) {
            let a = knots[index], b = knots[index + 1]
            guard b - a > 0.001 else { continue }
            let fa = geometry.vertical[index] - target, fb = geometry.vertical[index + 1] - target
            let rising = fa <= 0 && fb >= 0 && fa < fb
            let falling = fa >= 0 && fb <= 0 && fa > fb
            guard direction == .rising ? rising : falling else { continue }
            let instant = root(in: a...b, function: residual)
            guard instant >= start, instant < end, supported(instant) else { continue }
            // Reject tangencies and an event that merely rounds onto a threshold.
            if isCrossing(instant) { return Date(timeIntervalSince1970: instant) }
        }
        return nil
    }

    /// Earliest meridian transit in the location's local day. A transit still
    /// exists during polar night; this method does not imply daylight. It is
    /// solar noon (hour angle zero), not a claim of exact maximum altitude.
    public func solarNoon(on date: Date, location: AutomationLocation) -> Date? {
        guard let day = localDay(on: date, location: location) else { return nil }
        let start = day.start.timeIntervalSince1970, end = day.end.timeIntervalSince1970
        let utcMidnight = floor(start / 86_400) * 86_400
        var candidates: [Double] = []
        // Includes date-line rollover and rare historical 48-hour calendar days.
        for dayOffset in -1...3 {
            let anchor = utcMidnight + Double(dayOffset) * 86_400
            var candidate = anchor + (720 - 4 * location.longitude) * 60
            for _ in 0..<5 {
                candidate = anchor + (720 - 4 * location.longitude - ephemeris(candidate).equationMinutes) * 60
            }
            if candidate >= start, candidate < end, supported(candidate) { candidates.append(candidate) }
        }
        return candidates.min().map { Date(timeIntervalSince1970: $0) }
    }

    private func supported(_ seconds: Double) -> Bool {
        seconds.isFinite && seconds >= Self.firstSupportedSecond && seconds < Self.endSupportedSecond
    }

    private func valid(_ date: Date, location: AutomationLocation) -> Bool {
        supported(date.timeIntervalSince1970) && location.isValid
    }

    private func localDay(on date: Date, location: AutomationLocation) -> DateInterval? {
        guard valid(date, location: location), let zone = location.timeZone else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard let interval = calendar.dateInterval(of: .day, for: date),
              interval.duration.isFinite, interval.duration > 0, interval.duration <= 172_800 else { return nil }
        return interval
    }

    private func clamp(_ value: Double) -> Double { min(1, max(-1, value)) }

    private func normalized(_ degrees: Double) -> Double {
        let value = degrees.truncatingRemainder(dividingBy: 360)
        return value < 0 ? value + 360 : value
    }

    private func coordinates(_ seconds: Double, location: AutomationLocation) -> (vertical: Double, azimuth: Double) {
        let solar = ephemeris(seconds)
        let latitude = location.latitude * Self.radians
        // Continuous UTC solar time modulo a day; timezone offsets/DST cancel
        // out physically and are used only by localDay above.
        let utcMinutes = seconds.truncatingRemainder(dividingBy: 86_400) / 60
        let hourAngle = (normalized((utcMinutes + solar.equationMinutes) / 4 + location.longitude) - 180) * Self.radians
        let sinDeclination = sin(solar.declination), cosDeclination = cos(solar.declination)
        let vertical = sin(latitude) * sinDeclination + cos(latitude) * cosDeclination * cos(hourAngle)
        let east = -cosDeclination * sin(hourAngle)
        let north = cos(latitude) * sinDeclination - sin(latitude) * cosDeclination * cos(hourAngle)
        let azimuth = hypot(east, north) < 1e-12 ? 0 : normalized(atan2(east, north) / Self.radians)
        return (clamp(vertical), azimuth)
    }

    private func verticalSlope(_ seconds: Double, location: AutomationLocation) -> Double {
        // Differentiate sin(altitude), avoiding the asin singularity at zenith.
        (coordinates(seconds + 30, location: location).vertical -
         coordinates(seconds - 30, location: location).vertical) / 60
    }

    private func ephemeris(_ seconds: Double) -> (declination: Double, equationMinutes: Double) {
        let julianDay = seconds / 86_400 + 2_440_587.5
        let t = (julianDay - 2_451_545) / 36_525
        let meanLongitude = normalized(280.46646 + t * (36_000.76983 + 0.0003032 * t)) * Self.radians
        let meanAnomaly = normalized(357.52911 + t * (35_999.05029 - 0.0001537 * t)) * Self.radians
        let eccentricity = 0.016708634 - t * (0.000042037 + 0.0000001267 * t)
        let center = sin(meanAnomaly) * (1.914602 - t * (0.004817 + 0.000014 * t)) +
            sin(2 * meanAnomaly) * (0.019993 - 0.000101 * t) + sin(3 * meanAnomaly) * 0.000289
        let omega = (125.04 - 1934.136 * t) * Self.radians
        let apparentLongitude = meanLongitude + (center - 0.00569 - 0.00478 * sin(omega)) * Self.radians
        let obliquitySeconds = 21.448 - t * (46.815 + t * (0.00059 - 0.001813 * t))
        let obliquity = (23 + (26 + obliquitySeconds / 60) / 60 + 0.00256 * cos(omega)) * Self.radians
        let declination = asin(sin(obliquity) * sin(apparentLongitude))
        let y = pow(tan(obliquity / 2), 2)
        let equation = y * sin(2 * meanLongitude) - 2 * eccentricity * sin(meanAnomaly) +
            4 * eccentricity * y * sin(meanAnomaly) * cos(2 * meanLongitude) -
            0.5 * y * y * sin(4 * meanLongitude) - 1.25 * eccentricity * eccentricity * sin(2 * meanAnomaly)
        return (declination, 4 * equation / Self.radians)
    }

    private func root(in interval: ClosedRange<Double>, function: (Double) -> Double) -> Double {
        var left = interval.lowerBound, right = interval.upperBound
        var leftValue = function(left)
        if abs(leftValue) < 1e-14 { return left }
        if abs(function(right)) < 1e-14 { return right }
        for _ in 0..<48 {
            if right - left <= 0.005 { break }
            let midpoint = (left + right) / 2, value = function(midpoint)
            if (leftValue < 0 && value >= 0) || (leftValue > 0 && value <= 0) {
                right = midpoint
            } else { left = midpoint; leftValue = value }
        }
        return (left + right) / 2
    }

    private func extremum(in interval: ClosedRange<Double>, maximize: Bool,
                          function: (Double) -> Double) -> Double {
        let ratio = (sqrt(5.0) - 1) / 2
        var left = interval.lowerBound, right = interval.upperBound
        var a = right - ratio * (right - left), b = left + ratio * (right - left)
        var fa = function(a), fb = function(b)
        for _ in 0..<48 {
            if right - left <= 0.1 { break }
            if maximize ? fa < fb : fa > fb {
                left = a; a = b; fa = fb
                b = left + ratio * (right - left); fb = function(b)
            } else {
                right = b; b = a; fb = fa
                a = right - ratio * (right - left); fa = function(a)
            }
        }
        return (left + right) / 2
    }
}
