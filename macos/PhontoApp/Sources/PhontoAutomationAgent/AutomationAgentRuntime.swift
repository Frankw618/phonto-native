import AppKit
import Darwin
import Foundation
import OSLog
import PhontoCore

/// A single launchd-owned instance observes native events. The coordinator owns
/// execution/checkpoint decisions; this shell never renders wallpaper.
@MainActor
final class AutomationAgentRuntime {
    private let storage: AutomationStore
    private let coordinator: AutomationExecutionCoordinator
    private let control: AutomationControl
    private let session: AutomationAgentSession
    private let lease: Int32
    private let locationProvider: any AutomationLocationProviding
    private var locationGeneration: UInt64 = 0
    private var locationTask: Task<Void, Never>?
    private let logger = Logger(subsystem: "local.frank.phonto.manager", category: "Automation")
    private var timer: Timer?
    private var directorySource: (any DispatchSourceFileSystemObject)?
    private var appearanceObservation: NSKeyValueObservation?
    private var notificationTokens: [(NotificationCenter, NSObjectProtocol)] = []
    private var started = false

    init(identity: AutomationAppIdentity, directory: URL, backend: (any WallpaperBackend)? = nil,
         locationProvider: (any AutomationLocationProviding)? = nil) throws {
        storage = AutomationStore(directory: directory)
        self.locationProvider = locationProvider ?? SystemAutomationLocationProvider()
        control = AutomationControl(rootURL: directory)
        let backend = backend ?? BackendClient(executable: URL(fileURLWithPath: identity.appPath)
            .appendingPathComponent(AutomationInstallation.backendPath))
        try UninstallFiles.rejectSymlinks(directory)
        let lockURL = directory.appendingPathComponent("agent.lock")
        try UninstallFiles.rejectSymlinks(lockURL)
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw AutomationStoreError.io("Cannot open the automation instance lock.") }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1 else {
            close(descriptor)
            throw AutomationStoreError.unsafePath
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw AutomationStoreError.lockUnavailable
        }
        lease = descriptor
        do {
            // Authorization publishes its barrier while holding this same
            // lease. Recheck after acquisition, before any session/runtime write.
            try AutomationLocationProbeService.requireNoRetainedState()
            session = try control.makeSession(identity: identity)
            coordinator = try AutomationExecutionCoordinator(storage: storage, control: control,
                session: session, backend: backend,
                validateInstallation: { try AutomationInstallation.validate(identity) },
                confirmNoWriters: {
                    try AutomationInstallation.requireNoBackendWriters(stateRoot: directory.deletingLastPathComponent())
                }, appearance: {
                    NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
                })
        } catch {
            _ = flock(descriptor, LOCK_UN)
            close(descriptor)
            throw error
        }
    }

    deinit { _ = flock(lease, LOCK_UN); close(lease) }

    func start() throws {
        guard !started else { return }
        started = true
        coordinator.reschedule = { [weak self] interval in self?.armTimer(interval: interval) }
        coordinator.reportError = { [weak self] message in
            self?.logger.error("Automation requires attention: \(message, privacy: .private)")
        }
        coordinator.locationRequestHandler = { [weak self] request in self?.requestLocation(request) }
        coordinator.requestExit = { [weak self] in self?.exitAfterDrain() }
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.coordinator.notify(.appearance) }
        }
        observe(NSWorkspace.didWakeNotification, center: NSWorkspace.shared.notificationCenter, reason: .wake)
        observe(NSWorkspace.sessionDidBecomeActiveNotification, center: NSWorkspace.shared.notificationCenter, reason: .wake)
        observe(NSWorkspace.willSleepNotification, center: NSWorkspace.shared.notificationCenter, reason: .sleep)
        observe(.NSSystemClockDidChange, center: .default, reason: .clock)
        observe(.NSSystemTimeZoneDidChange, center: .default, reason: .clock)
        observe(.NSCalendarDayChanged, center: .default, reason: .clock)
        let descriptor = open(storage.directory.path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
        if descriptor >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                eventMask: [.write, .delete, .rename], queue: .main)
            source.setEventHandler { [weak self] in
                Task { @MainActor in self?.coordinator.notify(.configuration) }
            }
            source.setCancelHandler { close(descriptor) }
            directorySource = source
            source.resume()
        }
        // Publish startup evidence only after initialization and observation
        // setup succeeded. Registration alone cannot produce this receipt.
        do { try control.publishSession(session) }
        catch {
            removeObservations()
            started = false
            throw error
        }
        coordinator.notify(.start)
    }

    private func exitAfterDrain() {
        // The coordinator has already waited for every started backend and
        // persisted its outcome. Only native observations/location are cancelled.
        removeObservations()
        NSApp.terminate(nil)
    }

    private func removeObservations() {
        timer?.invalidate(); timer = nil
        appearanceObservation?.invalidate(); appearanceObservation = nil
        for (center, token) in notificationTokens { center.removeObserver(token) }
        notificationTokens.removeAll()
        directorySource?.cancel(); directorySource = nil
        requestLocation(false)
    }

    private func requestLocation(_ requested: Bool) {
        locationGeneration &+= 1
        let generation = locationGeneration
        locationTask?.cancel(); locationTask = nil
        locationProvider.cancel()
        guard requested else { return }
        locationTask = Task { [weak self] in
            guard let self else { return }
            let result = await self.locationProvider.request(allowAuthorizationPrompt: false)
            guard !Task.isCancelled, generation == self.locationGeneration else { return }
            self.coordinator.updateLocation(result)
        }
    }

    private func observe(_ name: Notification.Name, center: NotificationCenter,
                         reason: AutomationEvaluationReason) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.coordinator.notify(reason) }
        }
        notificationTokens.append((center, token))
    }

    private func armTimer(interval: TimeInterval) {
        timer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.coordinator.notify(.timer) }
        }
        timer.tolerance = min(1, interval / 10)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
}
