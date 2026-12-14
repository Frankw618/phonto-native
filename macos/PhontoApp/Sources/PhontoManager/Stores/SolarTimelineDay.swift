import Foundation
import PhontoCore

/// One immutable, shared editor-day snapshot. It contains no live location access.
struct SolarTimelineDay: Sendable, Equatable {
    struct Tick: Sendable, Equatable {
        let date: Date
        let minute: Int
        let hour: Int
        let label: String
        let position: SolarPosition
    }

    let interval: DateInterval
    let location: AutomationLocation
    let ticks: [Tick]
    let sunrise: Date?
    let sunset: Date?
    let noon: Date?
    let dateDescription: String
    private let displayLocale: Locale
    private let timeLabels: [String]
    private let repeatedHours: Set<Int>

    var lastSlot: Int { ticks.count - 1 }

    init?(on date: Date, location: AutomationLocation, locale: Locale = AppLanguage.current.locale) {
        guard location.isValid, let timeZone = location.timeZone else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let interval = calendar.dateInterval(of: .day, for: date) else { return nil }
        let calculator = SolarPositionCalculator()
        var ticks: [Tick] = []
        // Elapsed instants retain both repeated hours and omit missing hours on
        // daylight-saving transitions. Half-hour time-zone shifts work too.
        let count = Int((interval.duration / 900).rounded())
        guard (1...104).contains(count) else { return nil }
        for index in 0...count {
            let instant = interval.start.addingTimeInterval(Double(index) * 900)
            guard let position = calculator.position(at: instant, location: location) else { return nil }
            let parts = calendar.dateComponents([.hour, .minute], from: instant)
            let hour = parts.hour!, minute = parts.minute!
            ticks.append(Tick(date: instant, minute: minute, hour: hour,
                label: index == count ? "24:00" : String(format: "%02d:%02d", hour, minute), position: position))
        }
        let events = SolarCalculator().events(on: date, location: location)
        let hourOffsets = Dictionary(grouping: ticks.dropLast(), by: \.hour)
        let repeated = Set(hourOffsets.compactMap { hour, values in
            Set(values.map { timeZone.secondsFromGMT(for: $0.date) }).count > 1 ? hour : nil
        })
        self.interval = interval; self.location = location; self.ticks = ticks
        sunrise = events.sunrise; sunset = events.sunset
        noon = calculator.solarNoon(on: date, location: location)
        displayLocale = locale; repeatedHours = repeated
        timeLabels = ticks.enumerated().map { index, tick in
            index == count ? "24:00" : Self.formatTime(tick.date, hour: tick.hour,
                repeatedHours: repeated, locale: locale, zone: timeZone)
        }
        dateDescription = interval.start.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted,
            locale: locale, timeZone: timeZone)) + " · "
            + (timeZone.localizedName(for: .generic, locale: locale) ?? location.timeZoneIdentifier)
    }

    func slot(for date: Date) -> Double {
        min(Double(lastSlot), max(0, date.timeIntervalSince(interval.start) / 900))
    }

    func snappedSlot(_ value: Double) -> Int {
        guard value.isFinite else { return 0 }
        return Int(min(Double(lastSlot), max(0, value.rounded())))
    }

    func date(at slot: Double) -> Date {
        interval.start.addingTimeInterval(min(Double(lastSlot), max(0, slot)) * 900)
    }

    func timeDescription(at slot: Double, locale: Locale) -> String {
        if slot >= Double(lastSlot) { return "24:00" }
        if locale == displayLocale, slot >= 0, slot.rounded() == slot { return timeLabels[Int(slot)] }
        let instant = date(at: slot), zone = location.timeZone!
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        // A repeated wall-clock hour must remain distinguishable to both sighted
        // and VoiceOver users. The timeline itself is ordered by real instants.
        return Self.formatTime(instant, hour: calendar.component(.hour, from: instant),
                               repeatedHours: repeatedHours, locale: locale, zone: zone)
    }

    private static func formatTime(_ instant: Date, hour: Int, repeatedHours: Set<Int>, locale: Locale, zone: TimeZone) -> String {
        let text = instant.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: zone))
        return repeatedHours.contains(hour) ? text + " " + (zone.abbreviation(for: instant) ?? zone.identifier) : text
    }

    func position(at slot: Double) -> SolarPosition {
        // Saved fractional crossings and animation frames interpolate these
        // samples; neither needs astronomy work on the rendering thread.
        let value = min(Double(lastSlot), max(0, slot))
        let lower = Int(value), upper = min(lastSlot, lower + 1)
        let a = ticks[lower].position, b = ticks[upper].position, fraction = value - Double(lower)
        let delta = (b.azimuthDegrees - a.azimuthDegrees + 540).truncatingRemainder(dividingBy: 360) - 180
        return SolarPosition(altitudeDegrees: a.altitudeDegrees + (b.altitudeDegrees - a.altitudeDegrees) * fraction,
            azimuthDegrees: a.azimuthDegrees + delta * fraction, direction: fraction < 0.5 ? a.direction : b.direction)
    }
}

struct SolarTimelineSelection: Equatable, Sendable {
    var degrees: Double
    var direction: SolarDirection

    var summary: String {
        let phase: String
        switch degrees {
        case ..<(-18): phase = L10n.text("solar.phase_night")
        case ..<(-6): phase = L10n.text("solar.phase_faint")
        case ..<(-0.833): phase = L10n.text("solar.phase_twilight")
        case ..<6: phase = L10n.text("solar.phase_golden")
        default: phase = L10n.text("solar.phase_day")
        }
        return L10n.format("solar.rule_summary", phase,
                           L10n.text(direction == .rising ? "solar.rising" : "solar.falling"))
    }
}

/// Layout policy shared by the actual Layout and its boundary tests.
