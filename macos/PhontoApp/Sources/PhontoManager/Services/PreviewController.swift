import AVKit
import Observation
import PhontoCore
import SwiftUI

@MainActor @Observable
final class PreviewController {
    var player: AVPlayer?
    private(set) var isPlaying = true
    private(set) var playbackSpeed = 1.0
    private(set) var presentationSize: CGSize?
    private(set) var isNativeTrimming = false
    private(set) var isSeeking = false
    @ObservationIgnored var onPlaybackSpeedChanged: ((Double) -> Void)?
    @ObservationIgnored private let views = NSHashTable<AVPlayerView>.weakObjects()
    // KVO can run synchronously inside updateNSView. Internal flags must not
    // become SwiftUI dependencies and invalidate that same update on exit.
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var jumpObserver: NSObjectProtocol?
    @ObservationIgnored private var presentationObserver: NSKeyValueObservation?
    @ObservationIgnored private var speedObserver: NSKeyValueObservation?
    @ObservationIgnored private var rateObserver: NSKeyValueObservation?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var seekGeneration = UUID()
    @ObservationIgnored private var start = 0.0
    @ObservationIgnored private var end: Double?
    @ObservationIgnored private var trackOffset = 0.0
    @ObservationIgnored private var resumePlaybackAfterTrim = true
    @ObservationIgnored private var applyingSpeed = false
    @ObservationIgnored private var timelineTask: Task<Void, Never>?
    /// Player time of the draft's track-relative zero: the track start on a
    /// plain URL item, zero once the timeline is a truncated composition.
    var timelineOffset: Double { trackOffset }
    /// False while the container's declared length is being checked against
    /// the probed duration; trimming waits for it.
    private(set) var isTimelineReady = true
    private(set) var timelineFailure: String?
    /// Declared lengths beyond the probed samples by more than this are phantom.
    static let overstatementTolerance = 0.1

    func load(_ url: URL, edit: ClipEdit? = nil, trackStart: Double = 0, duration: Double? = nil, autoplay: Bool = true) {
        stop()
        let token = generation
        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        let value = AVPlayer(playerItem: item)
        value.isMuted = true
        value.actionAtItemEnd = .none
        player = value
        trackOffset = trackStart
        start = trackStart + (edit?.start ?? 0)
        end = edit.map { $0.end + trackStart }
        playbackSpeed = NativePlaybackControls.supportedSpeed(edit?.speed ?? 1) ?? 1
        value.defaultRate = Float(playbackSpeed)
        updatePlaybackBounds()
        attach(item: item, token: token)
        speedObserver = value.observe(\.defaultRate, options: [.new]) { [weak self, weak value] _, _ in
            // A native menu action occurs on the main thread. Publish it before
            // another button can capture the draft; a queued SwiftUI render is too late.
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let self, let value, self.generation == token, self.player === value else { return }
                    self.synchronizePlaybackSpeed()
                }
            } else {
                Task { @MainActor in
                    guard let self, let value, self.generation == token, self.player === value else { return }
                    self.synchronizePlaybackSpeed()
                }
            }
        }
        rateObserver = value.observe(\.rate, options: [.new]) { [weak self, weak value] _, _ in
            Task { @MainActor in
                guard let self, let value, self.generation == token, self.player === value, !self.isNativeTrimming else { return }
                // Read current desired state, never a stale queued rate payload.
                if self.isPlaying != (value.rate != 0) { self.isPlaying = value.rate != 0 }
                self.clampPlayingPosition()
            }
        }
        isPlaying = autoplay
        seekToStart(replacingPending: true)
        if autoplay { value.play() }
        isTimelineReady = duration == nil
        if let duration { truncateTimelineIfOverstated(asset: asset, trackStart: trackStart, duration: duration, token: token) }
    }

    /// Fragmented containers can declare far more than they hold (the probe
    /// measures samples; AVFoundation trusts the header). Trimming on the
    /// declared timeline would offer a phantom tail, so the item is replaced by
    /// a composition holding exactly the probed span, starting at zero.
    private func truncateTimelineIfOverstated(asset: AVURLAsset, trackStart: Double, duration: Double, token: UUID) {
        timelineTask = Task { @MainActor [weak self] in
            defer { if let self, self.generation == token { self.timelineTask = nil } }
            do {
                let timeline = try await PreviewTimeline.prepare(asset: asset, trackStart: trackStart, duration: duration,
                                                                 tolerance: Self.overstatementTolerance)
                try Task.checkCancellation()
                guard let self, self.generation == token, let player = self.player, !self.isNativeTrimming else { return }
                if let timeline {
                    // Item replacement can reset AVKit transport values. Restore
                    // the current intent while suppressing programmatic KVO writes.
                    let wasPlaying = player.rate != 0
                    let speed = self.playbackSpeed
                    self.applyingSpeed = true
                    defer { self.applyingSpeed = false }
                    let item = AVPlayerItem(asset: timeline)
                    self.detachItem()
                    self.start -= self.trackOffset
                    self.end = self.end.map { $0 - self.trackOffset }
                    self.trackOffset = 0
                    player.replaceCurrentItem(with: item)
                    if player.defaultRate != Float(speed) { player.defaultRate = Float(speed) }
                    for view in self.views.allObjects { NativePlaybackControls.select(speed, in: view) }
                    self.attach(item: item, token: token)
                    self.updatePlaybackBounds()
                    self.seekToStart(replacingPending: true)
                    if wasPlaying { player.play() } else { player.pause() }
                    self.isPlaying = wasPlaying
                }
                self.isTimelineReady = true
            } catch {
                guard !Task.isCancelled, let self, self.generation == token else { return }
                self.timelineFailure = L10n.format("ui.preview.timeline_failure", error.localizedDescription)
                self.isTimelineReady = false
            }
        }
    }

    private func attach(item: AVPlayerItem, token: UUID) {
        presentationObserver = item.observe(\.presentationSize, options: [.initial, .new]) { [weak self, weak item] _, _ in
            Task { @MainActor in
                guard let self, let item, self.generation == token, self.player?.currentItem === item else { return }
                let size = item.presentationSize
                guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
                if self.presentationSize != size { self.presentationSize = size }
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self, weak item] _ in
            MainActor.assumeIsolated {
                guard let self, let item, self.generation == token, self.player?.currentItem === item else { return }
                self.scheduleLoopAtNaturalEnd(item: item, lifetime: token)
            }
        }
        jumpObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemTimeJumped, object: item, queue: .main) { [weak self, weak item] _ in
            Task { @MainActor in
                guard let self, let item, self.generation == token, self.player?.currentItem === item else { return }
                self.clampPlayingPosition()
            }
        }
    }

    private func detachItem() {
        presentationObserver?.invalidate(); presentationObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let jumpObserver { NotificationCenter.default.removeObserver(jumpObserver) }
        endObserver = nil; jumpObserver = nil
        player?.currentItem?.cancelPendingSeeks()
    }

    func register(_ view: AVPlayerView) {
        if !views.contains(view) { views.add(view) }
        guard !isNativeTrimming else { return }
        let speed = playbackSpeed
        applyingSpeed = true
        defer { applyingSpeed = false }
        NativePlaybackControls.configure(view)
        // Attaching a player or replacing AVKit's speed list may reset
        // defaultRate to 1. Keep that programmatic setup out of the draft.
        if view.player !== player { view.player = player }
        if player?.defaultRate != Float(speed) { player?.defaultRate = Float(speed) }
        NativePlaybackControls.select(speed, in: view)
    }
    func unregister(_ view: AVPlayerView) { views.remove(view) }

    /// Only the selected defaultRate is an export speed. Pause, buffer stalls,
    /// frame stepping and scanning may change rate without changing this choice.
    func synchronizePlaybackSpeed() {
        guard !isNativeTrimming, !applyingSpeed, let player,
              let speed = NativePlaybackControls.supportedSpeed(Double(player.defaultRate)) else { return }
        let changed = playbackSpeed != speed
        if changed {
            playbackSpeed = speed
            onPlaybackSpeedChanged?(speed)
        }
        if player.rate > 0, abs(Double(player.rate) - speed) > 0.000001 { player.play() }
    }

    func update(_ edit: ClipEdit) {
        guard !isNativeTrimming, edit.start.isFinite, edit.end.isFinite, edit.end > edit.start,
              let speed = NativePlaybackControls.supportedSpeed(edit.speed) else { return }
        let newStart = edit.start + trackOffset, newEnd = edit.end + trackOffset
        let boundsChanged = newStart != start || newEnd != end
        start = newStart; end = newEnd
        setSpeed(speed)
        if boundsChanged {
            updatePlaybackBounds()
            seekToStart(replacingPending: true)
        }
    }

    private func setSpeed(_ speed: Double) {
        if playbackSpeed != speed { playbackSpeed = speed }
        guard let player else { return }
        let wasPlaying = player.rate > 0
        applyingSpeed = true
        defer { applyingSpeed = false }
        if player.defaultRate != Float(speed) { player.defaultRate = Float(speed) }
        for view in views.allObjects where view.player === player {
            NativePlaybackControls.select(speed, in: view)
        }
        if wasPlaying, abs(Double(player.rate) - speed) > 0.000001 { player.play() }
    }

    func toggle() {
        guard !isNativeTrimming, let player else { return }
        if player.rate != 0 { player.pause(); isPlaying = false }
        else { player.play(); isPlaying = true; clampPlayingPosition() }
    }

    private func playbackEnd() -> Double? {
        if let end { return end }
        guard let duration = player?.currentItem?.duration, duration.isNumeric else { return nil }
        return duration.seconds
    }
    private func clampPlayingPosition() {
        guard !isNativeTrimming, !isSeeking, let player, player.rate > 0 else { return }
        let current = player.currentTime().seconds
        guard current.isFinite else { return }
        if current < start || (playbackEnd().map { current >= $0 } ?? false) { seekToStart() }
    }
    private func scheduleLoopAtNaturalEnd(item: AVPlayerItem, lifetime: UUID) {
        guard !isNativeTrimming, !isSeeking, let player, player.rate > 0 else { return }
        let seekToken = seekGeneration
        let endedAt = player.currentTime().seconds
        Task { @MainActor [weak self, weak item] in
            guard let self, let item, self.generation == lifetime,
                  self.seekGeneration == seekToken, !self.isNativeTrimming, !self.isSeeking,
                  self.player?.currentItem === item, let player = self.player, player.rate > 0,
                  player.currentTime().seconds + 0.000001 >= endedAt else { return }
            // Fragmented media can naturally end before its declared duration.
            // Trust this item's end event, not equality with metadata. A newer
            // seek, pause, replacement or duplicate event cannot restart it.
            self.seekToStart()
        }
    }
    private func seekToStart(replacingPending: Bool = false) {
        guard !isNativeTrimming, let player, replacingPending || !isSeeking else { return }
        seekGeneration = UUID()
        let seekToken = seekGeneration, token = generation
        player.currentItem?.cancelPendingSeeks()
        isSeeking = true
        player.seek(to: CMTime(seconds: start, preferredTimescale: 1_000_000), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player] finished in
            Task { @MainActor in
                guard let self, let player, self.generation == token, self.seekGeneration == seekToken,
                      self.player === player, !self.isNativeTrimming else { return }
                self.isSeeking = false
                guard finished else { return }
                // AVFoundation may leave its timebase stopped after seeking
                // back from an end boundary even while desired rate is positive.
                // Re-arm only a CURRENT play request; a native pause (rate 0)
                // wins, and play() uses the latest selected defaultRate.
                if player.rate > 0 {
                    // A play() at an already-positive desired rate can be a
                    // no-op while the item timebase is stopped at its old end.
                    player.pause()
                    player.play()
                }
                self.isPlaying = player.rate != 0
            }
        }
    }
    private func updatePlaybackBounds() {
        player?.currentItem?.reversePlaybackEndTime = CMTime(seconds: start, preferredTimescale: 1_000_000)
        player?.currentItem?.forwardPlaybackEndTime = end.map { CMTime(seconds: $0, preferredTimescale: 1_000_000) } ?? .invalid
    }

    func suspendForNativeTrim() {
        guard !isNativeTrimming else { return }
        synchronizePlaybackSpeed()
        resumePlaybackAfterTrim = (player?.rate ?? 0) != 0
        isNativeTrimming = true
        seekGeneration = UUID()
        player?.currentItem?.cancelPendingSeeks()
        isSeeking = false
        player?.pause()
        player?.actionAtItemEnd = .pause
        updatePlaybackBounds()
    }

    func resumeAfterNativeTrim(_ edit: ClipEdit) {
        guard isNativeTrimming else { return }
        player?.pause()
        seekGeneration = UUID()
        player?.currentItem?.cancelPendingSeeks()
        isSeeking = false
        start = trackOffset + edit.start; end = trackOffset + edit.end
        setSpeed(NativePlaybackControls.supportedSpeed(edit.speed) ?? playbackSpeed)
        updatePlaybackBounds()
        player?.actionAtItemEnd = .none
        isNativeTrimming = false
        isPlaying = resumePlaybackAfterTrim
        seekToStart(replacingPending: true)
        if resumePlaybackAfterTrim { player?.play() }
    }

    func stop() {
        generation = UUID(); seekGeneration = UUID()
        timelineTask?.cancel(); timelineTask = nil; timelineFailure = nil
        speedObserver?.invalidate(); rateObserver?.invalidate(); presentationObserver?.invalidate()
        speedObserver = nil; rateObserver = nil; presentationObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let jumpObserver { NotificationCenter.default.removeObserver(jumpObserver) }
        endObserver = nil; jumpObserver = nil
        player?.pause(); player?.currentItem?.cancelPendingSeeks(); player?.replaceCurrentItem(with: nil)
        player = nil; presentationSize = nil; isSeeking = false; isNativeTrimming = false; isPlaying = false
        isTimelineReady = true; trackOffset = 0
        views.removeAllObjects()
    }
}

struct NativeVideoPreview: NSViewRepresentable {
    let player: AVPlayer?
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        let speed = Double(player?.defaultRate ?? 1)
        NativePlaybackControls.configure(view)
        view.setAccessibilityLabel(L10n.text("ui.preview.playback_accessibility"))
        view.player = player
        NativePlaybackControls.select(speed, in: view)
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {
        let speed = Double(player?.defaultRate ?? 1)
        if view.player !== player { view.player = player }
        NativePlaybackControls.configure(view)
        NativePlaybackControls.select(speed, in: view)
    }
    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) { view.player = nil }
}
