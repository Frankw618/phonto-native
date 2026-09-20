import AVKit
import PhontoCore
import SwiftUI

/// AVKit owns the yellow filmstrip. This bridge only starts its UI and reads the
/// chosen playback bounds; the Rust importer remains the only media writer.
struct NativeTrimPlayerView: NSViewRepresentable {
    let controller: PreviewController
    let draft: VideoDraft
    let requestID: Int
    let mayBegin: () -> Bool
    let activityChanged: (Bool) -> Void
    let readinessChanged: (Bool) -> Void
    let reviewed: (ClipEdit?, String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        NativePlaybackControls.configure(view)
        view.setAccessibilityLabel(L10n.text("ui.preview.trim_accessibility"))
        context.coordinator.update(parent: self, view: view)
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {
        context.coordinator.update(parent: self, view: view)
    }
    static func dismantleNSView(_ view: AVPlayerView, coordinator: Coordinator) {
        coordinator.invalidate(view: view)
        view.player = nil
    }

    @MainActor final class Coordinator {
        private var parent: NativeTrimPlayerView
        private var readinessTask: Task<Void, Never>?
        private var lastRequestID: Int?
        private var lifetime = UUID()
        private var readinessToken = UUID()
        private var session = NativeTrimSession()

        init(parent: NativeTrimPlayerView) { self.parent = parent }

        func update(parent: NativeTrimPlayerView, view: AVPlayerView) {
            self.parent = parent
            guard !session.isActive else { return }
            parent.controller.register(view)
            guard parent.controller.player != nil, parent.requestID > 0,
                  lastRequestID != parent.requestID else {
                if view.controlsStyle != .inline { view.controlsStyle = .inline }
                return
            }
            lastRequestID = parent.requestID
            readinessTask?.cancel()
            readinessToken = UUID()
            let attempt = readinessToken
            let token = lifetime
            let draftID = parent.draft.id
            if view.controlsStyle != .inline { view.controlsStyle = .inline }
            // Never enter AVKit's nested trimming UI inside updateNSView.
            readinessTask = Task { @MainActor [weak self, weak view] in
                guard let self, let view else { return }
                self.parent.readinessChanged(true)
                for _ in 0..<120 {
                    guard !Task.isCancelled, self.lifetime == token, self.readinessToken == attempt,
                          self.parent.draft.id == draftID, self.parent.mayBegin() else {
                        if self.lifetime == token, self.readinessToken == attempt {
                            self.readinessTask = nil
                            if view.controlsStyle != .inline { view.controlsStyle = .inline }
                            self.parent.readinessChanged(false)
                        }
                        return
                    }
                    if self.parent.controller.timelineFailure != nil {
                        self.readinessTask = nil
                        self.parent.readinessChanged(false)
                        return
                    }
                    guard let item = view.player?.currentItem else { break }
                    if item.status == .failed { break }
                    if item.status == .readyToPlay, view.window != nil, self.parent.controller.isTimelineReady,
                       view.bounds.width > 0, view.canBeginTrimming {
                        self.readinessTask = nil
                        self.parent.readinessChanged(false)
                        self.begin(view: view, item: item, lifetime: token, draftID: draftID)
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(80))
                }
                guard !Task.isCancelled, self.lifetime == token, self.readinessToken == attempt, self.parent.draft.id == draftID else { return }
                self.readinessTask = nil
                if view.controlsStyle != .inline { view.controlsStyle = .inline }
                self.parent.readinessChanged(false)
                guard self.parent.controller.timelineFailure == nil else { return }
                self.parent.reviewed(nil, L10n.text("ui.preview.trim_unavailable"))
            }
        }

        private func begin(view: AVPlayerView, item: AVPlayerItem, lifetime: UUID, draftID: UUID) {
            parent.controller.synchronizePlaybackSpeed()
            var snapshot = parent.draft.edit
            snapshot.speed = parent.controller.playbackSpeed
            guard parent.mayBegin(), view.player === parent.controller.player,
                  let token = session.begin(draftID: draftID, edit: snapshot,
                                            duration: parent.draft.duration, trackStart: parent.controller.timelineOffset) else { return }
            parent.controller.suspendForNativeTrim()
            parent.activityChanged(true)
            view.beginTrimming { [weak self, weak view, weak item] result in
                Task { @MainActor in
                    guard let self, let view, let item, self.lifetime == lifetime,
                          self.parent.draft.id == draftID,
                          view.player === self.parent.controller.player,
                          view.player?.currentItem === item else { return }
                    let decision: NativeTrimDecision = result == .okButton
                        ? .confirm(absoluteStart: item.reversePlaybackEndTime.isNumeric ? item.reversePlaybackEndTime.seconds : nil,
                                   absoluteEnd: item.forwardPlaybackEndTime.isNumeric ? item.forwardPlaybackEndTime.seconds : nil)
                        : .cancel
                    // Restore the shared native transport after the modal trim UI.
                    if view.controlsStyle != .inline { view.controlsStyle = .inline }
                    switch self.session.finish(token: token, draftID: draftID, decision: decision) {
                    case .ignored: return
                    case .accepted(let edit):
                        self.parent.controller.resumeAfterNativeTrim(edit)
                        self.parent.reviewed(edit, nil)
                    case .invalid(let previous):
                        self.parent.controller.resumeAfterNativeTrim(previous)
                        self.parent.reviewed(nil, L10n.text("ui.preview.trim_invalid"))
                    }
                    self.parent.activityChanged(false)
                }
            }
        }

        func invalidate(view: AVPlayerView? = nil) {
            lifetime = UUID()
            readinessTask?.cancel()
            readinessTask = nil
            session.invalidate()
            if let view { parent.controller.unregister(view) }
            // The surrounding editor owns stopping its player on disappearance.
        }
    }
}
