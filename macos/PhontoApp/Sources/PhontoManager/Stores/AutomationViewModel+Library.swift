import Darwin
import Foundation
import PhontoCore

extension AutomationViewModel {
    private func updateLocationWarning(_ current: AutomationRuntime?) {
        guard let current, let document = try? storage.loadRules(),
              current.lastSeenDocumentRevision == document.revision else {
            libraryLocationWarning = nil; return
        }
        libraryLocationWarning = Self.locationWarning(document: document, state: current.locationState)
    }

    /// A cached fix can keep solar rules working while a newly signed helper
    /// needs attention. The same resolver and expiry policy drive the agent.
    static func locationWarning(document: AutomationDocument, state: AutomationLocationState,
                                now: Date = Date(), timeZone: TimeZone = .current) -> String? {
        guard AutomationLocationPolicy.needsAutomaticLocation(document),
              state.status == .denied || state.status == .unavailable else { return nil }
        let choice = AutomationLocationPolicy.resolution(document: document, state: state, now: now, timeZone: timeZone)
        let timestamp: Date?
        switch choice?.source {
        case .automatic, .cached: timestamp = state.fix?.timestamp
        case .saved, .fallback: timestamp = choice?.location.capturedAt
        case nil: timestamp = nil
        }
        guard let timestamp else { return L10n.text("automation.location_no_cache") }
        let expiry = timestamp.addingTimeInterval(AutomationLocationPolicy.maximumCacheAge)
        let text = expiry.formatted(.dateTime.locale(AppLanguage.current.locale).month().day().hour().minute())
        return L10n.format("automation.location_cache_until", text)
    }

    /// Keep the visible cards current after a scheduled selection. A directory
    /// event is only a hint: heartbeat, policy and location writes need no list.
    /// There is no timer, registration, location acquisition or rule activation.
    func observeVisibleLibrary(_ library: AppStore, ready: () -> Void = {}) async {
        guard library.page == .wallpapers, !Task.isCancelled else { return }
        let descriptor = open(storage.directory.path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        let (events, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
            eventMask: [.write, .delete, .rename], queue: .main)
        source.setEventHandler { continuation.yield(()) }
        source.setCancelHandler { close(descriptor); continuation.finish() }
        source.activate()
        defer { source.cancel() }
        var last = try? storage.loadRuntime()
        updateLocationWarning(last)
        ready()
        for await _ in events {
            guard !Task.isCancelled, library.page == .wallpapers, !library.quitPending else { break }
            guard let current = try? storage.loadRuntime() else { continue }
            if current.recentResults != (last?.recentResults ?? []) ||
                current.lastResourceRepair != last?.lastResourceRepair ||
                (current.alignment?.phase.isTerminal == true && current.alignment != last?.alignment) {
                requestLibraryRefresh()
            }
            if last?.locationState != current.locationState || last?.lastSeenDocumentRevision != current.lastSeenDocumentRevision ||
               libraryLocationWarning != nil {
                updateLocationWarning(current)
            }
            last = current
            await refreshLibraryIfNeeded(library)
        }
    }
}
