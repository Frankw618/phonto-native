import CoreLocation
import Foundation

public enum AutomationLocationAuthorization: String, Sendable {
    case notDetermined, authorized, denied, restricted, unavailable
}

@MainActor
public protocol AutomationLocationProviding: AnyObject {
    var authorization: AutomationLocationAuthorization { get }
    func request(allowAuthorizationPrompt: Bool) async -> AutomationLocationUpdate
    func requestNewSample(after date: Date) async -> AutomationLocationUpdate
    func cancel()
}

public extension AutomationLocationProviding {
    /// Fixture/adaptor fallback. The probe still classifies the returned timestamp;
    /// this default never claims that a recent cached result is a new sample.
    func requestNewSample(after date: Date) async -> AutomationLocationUpdate {
        await request(allowAuthorizationPrompt: false)
    }
}

@MainActor
protocol AutomationLocationDriver: AnyObject {
    var authorization: AutomationLocationAuthorization { get }
    var eventHandler: ((AutomationLocationDriverEvent) -> Void)? { get set }
    func requestAuthorization()
    func requestLocation()
    func stop()
}

enum AutomationLocationDriverEvent {
    case authorization(AutomationLocationAuthorization)
    case update(AutomationLocationUpdate)
}

/// Constructing the provider does not create a CLLocationManager or request
/// permission. Only an explicit request may do so; agents always pass false.
@MainActor
public final class SystemAutomationLocationProvider: AutomationLocationProviding {
    public private(set) var authorization: AutomationLocationAuthorization = .notDetermined
    private let makeDriver: () -> any AutomationLocationDriver
    private let now: () -> Date
    private let timeout: Duration
    private let authorizationTimeout: Duration
    private let initialAuthorizationTimeout: Duration
    private var driver: (any AutomationLocationDriver)?
    private var requestID: UUID?
    private var requestedFix = false
    private var mayPrompt = false
    private var prompted = false
    private var minimumSampleDate: Date?
    private var cachedFix: AutomationLocationFix?
    private var deadline: Task<Void, Never>?
    private var sampleRetry: Task<Void, Never>?
    private var waiters: [(id: UUID, continuation: CheckedContinuation<AutomationLocationUpdate, Never>)] = []

    public convenience init() {
        self.init(makeDriver: { CoreLocationDriver() }, now: Date.init, timeout: .seconds(30))
    }

    init(makeDriver: @escaping () -> any AutomationLocationDriver, now: @escaping () -> Date,
         timeout: Duration, authorizationTimeout: Duration = .seconds(300),
         initialAuthorizationTimeout: Duration = .seconds(2)) {
        self.makeDriver = makeDriver; self.now = now; self.timeout = timeout
        self.authorizationTimeout = authorizationTimeout
        self.initialAuthorizationTimeout = initialAuthorizationTimeout
    }

    public func request(allowAuthorizationPrompt: Bool) async -> AutomationLocationUpdate {
        await request(allowAuthorizationPrompt: allowAuthorizationPrompt, newerThan: nil)
    }

    public func requestNewSample(after date: Date) async -> AutomationLocationUpdate {
        await request(allowAuthorizationPrompt: false, newerThan: date)
    }

    private func request(allowAuthorizationPrompt: Bool, newerThan: Date?) async -> AutomationLocationUpdate {
        guard !Task.isCancelled else { return .failed("The location request was cancelled.") }
        let callerID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiters.append((callerID, continuation))
                guard requestID == nil else { return }
                begin(allowAuthorizationPrompt: allowAuthorizationPrompt, newerThan: newerThan)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelCaller(callerID) }
        }
    }

    public func cancel() {
        guard requestID != nil else { return }
        finish(.failed("The location request was cancelled."))
    }

    private func cancelCaller(_ identifier: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == identifier }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: .failed("The location request was cancelled."))
        if waiters.isEmpty { finish(.failed("The location request was cancelled.")) }
    }

    private func begin(allowAuthorizationPrompt: Bool, newerThan: Date?) {
        let identifier = UUID()
        requestID = identifier; requestedFix = false; prompted = false
        mayPrompt = allowAuthorizationPrompt; minimumSampleDate = newerThan; cachedFix = nil
        let native = makeDriver()
        driver = native
        native.eventHandler = { [weak self] event in
            guard let self, self.requestID == identifier else { return }
            self.receive(event)
        }
        authorization = native.authorization
        switch authorization {
        case .authorized: startFix()
        case .notDetermined:
            // A newly created manager reports its initial authorization through
            // the delegate. Give that registration a bounded chance to settle.
            armDeadline(initialAuthorizationTimeout) { provider in
                provider.handleAuthorization(provider.driver?.authorization ?? .unavailable)
            }
        case .denied, .restricted: finish(.denied)
        case .unavailable: finish(.unavailable("Location Services are unavailable on this Mac."))
        }
    }

    private func receive(_ event: AutomationLocationDriverEvent) {
        switch event {
        case .authorization(let value):
            handleAuthorization(value)
        case .update(let update):
            guard requestedFix else {
                // Some native registrations report a transient location error
                // while the person is still deciding the permission prompt.
                // Authorization callbacks, not this error, own that decision.
                if let current = driver?.authorization, current != .notDetermined { handleAuthorization(current) }
                return
            }
            if case .denied = update { authorization = .denied }
            if case .fix(let fix) = update {
                let age = now().timeIntervalSince(fix.timestamp)
                if let minimumSampleDate, fix.isValid, fix.timestamp <= minimumSampleDate {
                    if (-30...300).contains(age) { cachedFix = fix }
                    scheduleSampleRetry()
                    return
                }
                guard fix.isValid, (-30...300).contains(age) else {
                    finish(.failed("Location Services did not return a fresh, sufficiently accurate location."))
                    return
                }
            }
            finish(update)
        }
    }

    private func startFix() {
        guard requestID != nil, !requestedFix else { return }
        requestedFix = true
        armDeadline(timeout) { provider in
            if let cached = provider.cachedFix { provider.finish(.fix(cached)) }
            else { provider.finish(.failed("Location did not become available within 30 seconds.")) }
        }
        driver?.requestLocation()
    }

    private func handleAuthorization(_ value: AutomationLocationAuthorization) {
        authorization = value
        switch value {
        case .authorized: startFix()
        case .denied, .restricted: finish(.denied)
        case .unavailable: finish(.unavailable("Location Services are unavailable on this Mac."))
        case .notDetermined:
            guard !requestedFix else { finish(.unavailable("Location authorization is no longer available.")); return }
            guard mayPrompt else {
                finish(.unavailable("Authorize the requesting Phonto application before using its location updates."))
                return
            }
            guard !prompted else { return }
            prompted = true
            armDeadline(authorizationTimeout) { provider in
                provider.finish(.unavailable("Location authorization was not completed."))
            }
            driver?.requestAuthorization()
        }
    }

    private func armDeadline(_ duration: Duration, action: @escaping @MainActor (SystemAutomationLocationProvider) -> Void) {
        deadline?.cancel()
        let identifier = requestID
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard let self, self.requestID == identifier, identifier != nil else { return }
            action(self)
        }
    }

    private func scheduleSampleRetry() {
        guard sampleRetry == nil else { return }
        let identifier = requestID
        sampleRetry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let self, self.requestID == identifier, identifier != nil else { return }
            self.sampleRetry = nil
            self.driver?.requestLocation()
        }
    }

    private func finish(_ result: AutomationLocationUpdate) {
        requestID = nil
        deadline?.cancel(); deadline = nil
        sampleRetry?.cancel(); sampleRetry = nil
        driver?.eventHandler = nil
        driver?.stop(); driver = nil
        let pending = waiters; waiters.removeAll()
        for waiter in pending { waiter.continuation.resume(returning: result) }
    }
}

@MainActor
private final class CoreLocationDriver: NSObject, AutomationLocationDriver, @preconcurrency CLLocationManagerDelegate {
    var eventHandler: ((AutomationLocationDriverEvent) -> Void)?
    private let manager: CLLocationManager

    override init() {
        manager = CLLocationManager()
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
    }

    var authorization: AutomationLocationAuthorization {
        guard CLLocationManager.locationServicesEnabled() else { return .unavailable }
        switch manager.authorizationStatus {
        case .notDetermined: return .notDetermined
        case .restricted: return .restricted
        case .denied: return .denied
        case .authorized, .authorizedAlways: return .authorized
        @unknown default: return .unavailable
        }
    }

    func requestAuthorization() { manager.requestWhenInUseAuthorization() }
    func requestLocation() { manager.requestLocation() }
    func stop() { manager.stopUpdatingLocation(); manager.delegate = nil }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard manager === self.manager else { return }
        eventHandler?(.authorization(authorization))
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard manager === self.manager, let latest = locations.max(by: { $0.timestamp < $1.timestamp }) else { return }
        eventHandler?(.update(.fix(AutomationLocationFix(latitude: latest.coordinate.latitude,
            longitude: latest.coordinate.longitude, timestamp: latest.timestamp,
            horizontalAccuracy: latest.horizontalAccuracy, systemTimeZoneID: TimeZone.autoupdatingCurrent.identifier))))
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        guard manager === self.manager else { return }
        if (error as? CLError)?.code == .denied { eventHandler?(.update(.denied)) }
        else { eventHandler?(.update(.failed("Location Services could not determine the current location."))) }
    }
}
