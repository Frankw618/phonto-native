import Foundation

/// Pure event calculation. Applying an occurrence and writing checkpoints belong
/// to the agent; this type never reads or corrects the current wallpaper selection.
public struct AutomationScheduler: Sendable {
    public let timeZone: TimeZone
    private let solarPosition = SolarPositionCalculator()

    public init(timeZone: TimeZone = .current) { self.timeZone = timeZone }

    /// Resolves one explicit initialization from the current configuration, not
    /// from event-processing baselines. Time rules take precedence; a matching
    /// appearance is a fallback only when no timed occurrence can be resolved.
    public func currentTarget(document: AutomationDocument, at instant: Date,
                              appearance: AutomationAppearance,
                              locationState: AutomationLocationState? = nil) -> AutomationOccurrence? {
        guard document.globalEnabled, (try? document.validate()) != nil else { return nil }
        let location = AutomationLocationPolicy.resolvedLocation(document: document, state: locationState,
                                                                 now: instant, timeZone: timeZone)
        var timed: AutomationOccurrence?
        var matchingAppearance: AutomationOccurrence?
        for (index, rule) in document.rules.enumerated() {
            switch rule.trigger {
            case .appearance(let desired):
                if desired == appearance, matchingAppearance == nil {
                    matchingAppearance = makeOccurrence(rule: rule, at: instant, index: index)
                }
            case .daily, .solarAltitude:
                // latestTimed bounds its calendar search to one annual solar cycle.
                if let candidate = latestTimed(rule: rule, index: index, location: location,
                    after: .distantPast, through: instant, baseline: document.activatedAt),
                   timed == nil || candidate.scheduledAt > timed!.scheduledAt {
                    timed = candidate
                }
            }
        }
        return timed ?? matchingAppearance
    }

    /// Coalesces a sleep/restart interval to the most recent due occurrence.
    /// An appearance change is supplied only after an observed transition; the
    /// initial observation is a baseline and must not be passed as a transition.
    public func latestDue(document: AutomationDocument, after: Date, through: Date,
                          appearanceChange: AutomationAppearanceChange? = nil,
                          locationState: AutomationLocationState? = nil,
                          consumedSolarIDs: Set<String> = []) -> AutomationOccurrence? {
        guard document.globalEnabled, (try? document.validate()) != nil, through > after else { return nil }
        let location = AutomationLocationPolicy.resolvedLocation(document: document, state: locationState,
                                                                 now: through, timeZone: timeZone)
        var winner: AutomationOccurrence?
        for (index, rule) in document.rules.enumerated() {
            var lower = max(after, document.activatedAt, rule.activatedAt)
            if rule.trigger.isSolar, let context = locationState?.solarContextBaseline { lower = max(lower, context) }
            guard through > lower else { continue }
            let occurrence: AutomationOccurrence?
            switch rule.trigger {
            case .appearance(let desired):
                if let change = appearanceChange, change.appearance == desired,
                   change.at > lower, change.at <= through {
                    occurrence = makeOccurrence(rule: rule, at: change.at, index: index)
                } else {
                    occurrence = nil
                }
            case .daily, .solarAltitude:
                occurrence = latestTimed(rule: rule, index: index, location: location,
                                         after: lower, through: through, baseline: document.activatedAt)
            }
            if let occurrence, winner == nil || occurrence.scheduledAt > winner!.scheduledAt {
                // Equal timestamps keep the first rule in the saved list.
                winner = occurrence
            }
        }
        return winner?.solarEventID.map({ consumedSolarIDs.contains($0) }) == true ? nil : winner
    }

    /// Appearance changes cannot be predicted. This reports the next clock/solar
    /// event, searching through one annual solar cycle for polar locations.
    public func nextOccurrence(document: AutomationDocument, after: Date,
                               locationState: AutomationLocationState? = nil,
                               consumedSolarIDs: Set<String> = []) -> AutomationOccurrence? {
        guard document.globalEnabled, (try? document.validate()) != nil else { return nil }
        let location = AutomationLocationPolicy.resolvedLocation(document: document, state: locationState,
                                                                 now: after, timeZone: timeZone)
        var cursor = after
        for _ in 0...consumedSolarIDs.count {
            var winner: AutomationOccurrence?
            for (index, rule) in document.rules.enumerated() {
                var lower = max(cursor, document.activatedAt, rule.activatedAt)
                if rule.trigger.isSolar, let context = locationState?.solarContextBaseline { lower = max(lower, context) }
                guard let occurrence = nextTimed(rule: rule, index: index, location: location,
                                                 after: lower, baseline: document.activatedAt) else { continue }
                if winner == nil || occurrence.scheduledAt < winner!.scheduledAt { winner = occurrence }
            }
            guard let winner else { return nil }
            guard winner.solarEventID.map({ consumedSolarIDs.contains($0) }) == true else { return winner }
            // A consumed winner also suppresses lower-priority rules tied at
            // that instant. GPS jitter must not promote yesterday's loser.
            cursor = winner.scheduledAt
        }
        return nil
    }

    private func latestTimed(rule: AutomationRule, index: Int, location: AutomationLocation?,
                             after: Date, through: Date, baseline: Date) -> AutomationOccurrence? {
        guard let calendar = calendar(for: rule.trigger, location: location) else { return nil }
        let anchor = calendar.startOfDay(for: through)
        // A solar event cannot be absent for more than a full annual cycle. This
        // bound also makes damaged, extremely old checkpoints cheap to inspect.
        for offset in stride(from: 0, through: -370, by: -1) {
            guard let day = calendar.date(byAdding: .day, value: offset, to: anchor),
                  let dayEnd = calendar.date(byAdding: .day, value: 1, to: day) else { continue }
            if dayEnd <= after { break }
            guard let event = scheduledDate(rule: rule, on: day, calendar: calendar, location: location),
                  event > after, event <= through else { continue }
            return makeOccurrence(rule: rule, at: event, index: index, day: day,
                                  baseline: baseline, calendar: calendar)
        }
        return nil
    }

    private func nextTimed(rule: AutomationRule, index: Int, location: AutomationLocation?,
                           after: Date, baseline: Date) -> AutomationOccurrence? {
        guard let calendar = calendar(for: rule.trigger, location: location) else { return nil }
        let anchor = calendar.startOfDay(for: after)
        for offset in 0...370 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: anchor),
                  let event = scheduledDate(rule: rule, on: day, calendar: calendar, location: location),
                  event > after else { continue }
            return makeOccurrence(rule: rule, at: event, index: index, day: day,
                                  baseline: baseline, calendar: calendar)
        }
        return nil
    }

    private func scheduledDate(rule: AutomationRule, on day: Date, calendar: Calendar,
                               location: AutomationLocation?) -> Date? {
        switch rule.trigger {
        case .appearance: return nil
        case let .daily(hour, minute):
            guard let interval = calendar.dateInterval(of: .day, for: day),
                  let result = calendar.nextDate(after: interval.start.addingTimeInterval(-1),
                    matching: DateComponents(hour: hour, minute: minute, second: 0),
                    matchingPolicy: .nextTime, repeatedTimePolicy: .first, direction: .forward),
                  result < interval.end else { return nil }
            // A missing wall-clock time advances to the next valid local instant;
            // a repeated time uses the first occurrence, once on that local date.
            return result
        case let .solarAltitude(degrees, direction):
            guard let location else { return nil }
            return solarPosition.crossing(altitudeDegrees: degrees, direction: direction, on: day, location: location)
        }
    }

    private func calendar(for trigger: AutomationTrigger, location: AutomationLocation?) -> Calendar? {
        var calendar = Calendar(identifier: .gregorian)
        switch trigger {
        case .appearance: return nil
        case .daily: calendar.timeZone = timeZone
        case .solarAltitude:
            guard let location, location.isValid else { return nil }
            calendar.timeZone = timeZone
        }
        return calendar
    }

    private func makeOccurrence(rule: AutomationRule, at date: Date, index: Int, day: Date? = nil,
                                baseline: Date? = nil, calendar: Calendar? = nil) -> AutomationOccurrence {
        var solarIdentity: String?
        if case .solarAltitude(_, let direction) = rule.trigger, let day, let calendar, let baseline {
            let components = calendar.dateComponents([.year, .month, .day], from: day)
            let localDate = String(format: "%04d-%02d-%02d", components.year!, components.month!, components.day!)
            let activation = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"),
                                    max(baseline, rule.activatedAt).timeIntervalSince1970)
            let event = "altitude-\(direction.rawValue)"
            solarIdentity = "solar:\(rule.id.uuidString.lowercased()):\(activation):\(localDate):\(event)"
        }
        return AutomationOccurrence(ruleID: rule.id, targetID: rule.targetID, scheduledAt: date,
                                    ruleIndex: index, solarEventID: solarIdentity)
    }
}
