import Foundation

public enum AutomationLocationStatus: String, Codable, Sendable {
    case idle, requesting, ready, denied, failed, unavailable
}

public struct AutomationLocationFix: Codable, Sendable, Equatable {
    public var latitude: Double
    public var longitude: Double
    public var timestamp: Date
    public var horizontalAccuracy: Double
    public var systemTimeZoneID: String

    public init(latitude: Double, longitude: Double, timestamp: Date,
                horizontalAccuracy: Double, systemTimeZoneID: String) {
        self.latitude = latitude; self.longitude = longitude; self.timestamp = timestamp
        self.horizontalAccuracy = horizontalAccuracy; self.systemTimeZoneID = systemTimeZoneID
    }

    public var isValid: Bool {
        latitude.isFinite && longitude.isFinite && (-90...90).contains(latitude)
            && (-180...180).contains(longitude) && timestamp.timeIntervalSince1970.isFinite
            && horizontalAccuracy.isFinite && (0...10_000).contains(horizontalAccuracy)
            && TimeZone(identifier: systemTimeZoneID) != nil
    }

    public func location(in timeZone: TimeZone) -> AutomationLocation {
        AutomationLocation(latitude: latitude, longitude: longitude,
                           timeZoneIdentifier: timeZone.identifier)
    }
}

public enum AutomationLocationUpdate: Sendable, Equatable {
    case fix(AutomationLocationFix)
    case denied
    case failed(String)
    case unavailable(String)
}

public enum AutomationResolvedLocationSource: String, Sendable {
    case automatic, cached, saved, fallback
}

public struct AutomationLocationResolution: Sendable, Equatable {
    public let location: AutomationLocation
    public let source: AutomationResolvedLocationSource
}

/// Owned by the agent's runtime document. Coordinates never write rules.json.
public struct AutomationLocationState: Codable, Sendable, Equatable {
    public var status: AutomationLocationStatus
    public var fix: AutomationLocationFix?
    public var requestedAt: Date?
    public var lastAttemptAt: Date?
    public var failureMessage: String?
    /// Last effective coordinates/time zone, including an explicit fallback.
    public var solarContext: AutomationLocation?
    public var solarContextBaseline: Date?

    public init(status: AutomationLocationStatus = .idle, fix: AutomationLocationFix? = nil,
                requestedAt: Date? = nil, lastAttemptAt: Date? = nil, failureMessage: String? = nil,
                solarContext: AutomationLocation? = nil, solarContextBaseline: Date? = nil) {
        self.status = status; self.fix = fix; self.requestedAt = requestedAt
        self.lastAttemptAt = lastAttemptAt; self.failureMessage = failureMessage
        self.solarContext = solarContext; self.solarContextBaseline = solarContextBaseline
    }

    public func validate() throws {
        guard fix?.isValid != false, solarContext?.isValid != false,
              [requestedAt, lastAttemptAt, solarContextBaseline].compactMap({ $0 })
                .allSatisfy({ $0.timeIntervalSince1970.isFinite }),
              (failureMessage?.utf8.count ?? 0) <= 8192 else {
            throw AutomationStoreError.invalidDocument("Invalid automatic location state.")
        }
    }
}

/// Pure location selection and cache policy. The native adapter owns permission
/// prompts and the 30-second request timeout; this type has no system side effects.
public enum AutomationLocationPolicy {
    public static let requestInterval: TimeInterval = 3600
    public static let maximumFixAge: TimeInterval = 300
    public static let maximumCacheAge: TimeInterval = 86400
    public static let meaningfulDistanceMeters = 10_000.0

    public static func needsAutomaticLocation(_ document: AutomationDocument) -> Bool {
        document.globalEnabled && document.autoUpdateLocation && document.rules.contains { $0.trigger.isSolar }
    }

    public static func shouldRequest(document: AutomationDocument, state: AutomationLocationState,
                                     now: Date, timeZone: TimeZone, force: Bool = false) -> Bool {
        guard needsAutomaticLocation(document), state.status != .requesting else { return false }
        if let lastAttempt = state.lastAttemptAt, document.activatedAt > lastAttempt { return true }
        let elapsed = state.lastAttemptAt.map { now.timeIntervalSince($0) } ?? .infinity
        // Explicit configuration changes may retry immediately. System events
        // coalesce to at most one request a minute, normal refresh to hourly.
        if force { return elapsed >= 60 || state.lastAttemptAt == nil }
        if let fix = state.fix, fix.systemTimeZoneID != timeZone.identifier { return elapsed >= 60 }
        return elapsed >= requestInterval || elapsed < 0
    }

    public static func resolvedLocation(document: AutomationDocument, state: AutomationLocationState?,
                                        now: Date, timeZone: TimeZone) -> AutomationLocation? {
        resolution(document: document, state: state, now: now, timeZone: timeZone)?.location
    }

    public static func resolution(document: AutomationDocument, state: AutomationLocationState?,
                                  now: Date, timeZone: TimeZone) -> AutomationLocationResolution? {
        let saved = document.location.flatMap { value -> AutomationLocation? in
            value.isValid && value.timeZoneIdentifier == timeZone.identifier ? value : nil
        }
        guard document.autoUpdateLocation else {
            return saved.map { AutomationLocationResolution(location: $0, source: .saved) }
        }
        let cached = state?.fix.flatMap { fix -> AutomationLocationFix? in
            fix.isValid && fix.systemTimeZoneID == timeZone.identifier &&
                (-30...maximumCacheAge).contains(now.timeIntervalSince(fix.timestamp)) ? fix : nil
        }
        // An explicitly acquired sample is usable immediately, including while
        // switching is off. It must not wait for, or lose to, an older checkpoint.
        // Legacy manual fallbacks retain their failure-only eligibility below.
        if let saved, saved.source == .oneTime, let captured = saved.capturedAt,
           (-30...maximumCacheAge).contains(now.timeIntervalSince(captured)),
           cached == nil || captured > cached!.timestamp {
            return AutomationLocationResolution(location: saved, source: .saved)
        }
        guard let state else { return nil }
        if let fix = cached {
            let fresh = state.status == .ready && now.timeIntervalSince(fix.timestamp) <= maximumFixAge
            return AutomationLocationResolution(location: fix.location(in: timeZone), source: fresh ? .automatic : .cached)
        }
        switch state.status {
        case .denied, .failed, .unavailable:
            guard let saved, saved.source != nil, let captured = saved.capturedAt,
                  (-30...maximumCacheAge).contains(now.timeIntervalSince(captured)) else { return nil }
            return AutomationLocationResolution(location: saved, source: .fallback)
        case .idle, .ready, .requesting: return nil
        }
    }

    public static func applying(_ update: AutomationLocationUpdate, to state: AutomationLocationState,
                                now: Date, timeZone: TimeZone) -> AutomationLocationState {
        var result = state
        result.requestedAt = nil
        result.lastAttemptAt = now
        switch update {
        case .fix(let fix):
            guard fix.isValid, fix.systemTimeZoneID == timeZone.identifier,
                  (-30...maximumFixAge).contains(now.timeIntervalSince(fix.timestamp)) else {
                result.status = .failed
                result.failureMessage = "The location result was stale, inaccurate, or used an earlier system time zone."
                return result
            }
            result.fix = fix; result.status = .ready; result.failureMessage = nil
        case .denied:
            result.status = .denied; result.failureMessage = "Location permission was denied."
        case .failed(let message):
            result.status = .failed; result.failureMessage = bounded(message)
        case .unavailable(let message):
            result.status = .unavailable; result.failureMessage = bounded(message)
        }
        return result
    }

    /// A new city/time zone affects solar rules only. Cache renewal within the
    /// same city retains its baseline and stable daily event identities.
    public static func reconcileContext(document: AutomationDocument, state: inout AutomationLocationState,
                                        now: Date, timeZone: TimeZone) {
        guard let resolved = resolvedLocation(document: document, state: state, now: now, timeZone: timeZone) else { return }
        if let previous = state.solarContext {
            if previous.timeZoneIdentifier != timeZone.identifier || distance(previous, resolved) >= meaningfulDistanceMeters {
                state.solarContextBaseline = now
                state.solarContext = resolved
            }
        } else {
            state.solarContext = resolved
            // Existing fixed-location rules retain their missed-event behavior.
            // First automatic acquisition and a changed legacy time zone do not
            // retroactively invent solar events at the newly known location.
            if document.autoUpdateLocation || document.location?.timeZoneIdentifier != timeZone.identifier {
                state.solarContextBaseline = now
            }
        }
    }

    private static func distance(_ first: AutomationLocation, _ second: AutomationLocation) -> Double {
        let radians = Double.pi / 180
        let dLat = (second.latitude - first.latitude) * radians
        let dLon = (second.longitude - first.longitude) * radians
        let a = pow(sin(dLat / 2), 2) + cos(first.latitude * radians) * cos(second.latitude * radians) * pow(sin(dLon / 2), 2)
        return 6_371_000 * 2 * atan2(sqrt(max(0, a)), sqrt(max(0, 1 - a)))
    }

    private static func bounded(_ message: String) -> String {
        var bytes = Array(message.utf8.prefix(8192))
        if let result = String(bytes: bytes, encoding: .utf8) { return result }
        while !bytes.isEmpty {
            bytes.removeLast()
            if let result = String(bytes: bytes, encoding: .utf8) { return result }
        }
        return ""
    }
}
