import AVFoundation
import Observation
import PhontoCore

/// The output clock drives both views. Step through the verified presentation
/// timestamps rather than extrapolating a constant cadence for VFR sources.
@MainActor @Observable
final class ComparisonPlayback {
    let reference = AVPlayer()
    let processed = AVPlayer()
    private(set) var sample: ComparisonSample?
    private(set) var previous: ComparisonSample?
    private(set) var playing = false
    private(set) var position = 0.0
    private(set) var loading = false
    private(set) var comparingRenders = false
    var error: String?
    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var seekToken = UUID()
    @ObservationIgnored private var prepareTask: Task<Void, Never>?
    @ObservationIgnored private var seekTask: Task<Void, Never>?
    @ObservationIgnored private var original: AVPlayerItem?

    init() {
        for player in [reference, processed] {
            player.isMuted = true
            player.automaticallyWaitsToMinimizeStalling = false
            player.actionAtItemEnd = .pause
        }
    }

    @discardableResult func load(_ clip: ComparisonSample) -> Task<Void, Never> {
        pause()
        prepareTask?.cancel()
        let token = UUID()
        generation = token
        loading = true; error = nil
        let prior = sample
        let task = Task { [weak self] in
            do {
                let item = try await Self.originalItem(clip.request)
                guard let self, token == generation, !Task.isCancelled else { return }
                releaseObservers()
                let canCompare = prior?.request.edit == clip.request.edit &&
                    prior?.request.sourceToken == clip.request.sourceToken && prior?.request.url == clip.request.url
                previous = canCompare ? prior : nil
                comparingRenders = false
                original = item
                reference.replaceCurrentItem(with: item)
                processed.replaceCurrentItem(with: AVPlayerItem(url: clip.url))
                sample = clip
                position = 0
                observe(token)
                loading = false
                prepareTask = nil
                seek(0)
            } catch {
                guard let self, token == generation, !Task.isCancelled else { return }
                loading = false; prepareTask = nil
                self.error = error.localizedDescription
                if sample != nil { releaseObservers(); observe(token) }
            }
        }
        prepareTask = task
        return task
    }

    private static func originalItem(_ request: ComparisonRequest) async throws -> AVPlayerItem {
        let asset = AVURLAsset(url: request.url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw PreviewTimeline.Failure.missingVideo }
        let transform = try await track.load(.preferredTransform)
        let composition = AVMutableComposition()
        guard let output = composition.addMutableTrack(withMediaType: .video,
              preferredTrackID: kCMPersistentTrackID_Invalid) else { throw PreviewTimeline.Failure.cannotCreateTrack }
        let source = CMTimeRange(start: time(request.trackStart + request.edit.start),
                                 duration: time(request.edit.end - request.edit.start))
        try output.insertTimeRange(source, of: track, at: .zero)
        output.preferredTransform = transform
        output.scaleTimeRange(CMTimeRange(start: .zero, duration: source.duration), toDuration: time(request.edit.outputDuration))
        return AVPlayerItem(asset: composition)
    }

    func usePrevious(_ enabled: Bool) {
        guard sample != nil, !loading, enabled != comparingRenders, let original, let previous else { return }
        pause()
        comparingRenders = enabled
        reference.replaceCurrentItem(with: enabled ? AVPlayerItem(url: previous.url) : original)
        seek(position)
    }

    private func observe(_ token: UUID) {
        observer = processed.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 24), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.generation == token, self.playing, self.seekTask == nil, time.isNumeric else { return }
                self.position = min(time.seconds, self.sample?.duration ?? 0)
                if abs(self.reference.currentTime().seconds - time.seconds) > 0.075 {
                    self.reference.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
                }
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
            object: processed.currentItem, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.generation == token, self.playing else { return }
                    self.pause()
                    self.seek(0)
                }
            }
    }

    private static func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 120_000_000)
    }

    func pause() {
        playing = false
        seekToken = UUID()
        seekTask?.cancel(); seekTask = nil
        for player in [processed, reference] {
            player.pause()
            player.currentItem?.cancelPendingSeeks()
        }
    }

    func togglePlayback() {
        if playing { pause(); return }
        guard let sample else { return }
        seek(position >= (sample.times.last ?? sample.duration) ? 0 : position, play: true)
    }

    func seek(_ value: Double, play: Bool = false) {
        guard let sample, !loading, value.isFinite else { return }
        pause()
        let token = seekToken
        let target = min(max(0, value), sample.times.last ?? sample.duration)
        position = target
        playing = play
        let time = Self.time(target)
        seekTask = Task { [weak self, processed, reference] in
            // A successful seek alone does not establish readiness. Calling
            // setRate(atHostTime:) while an item is loading raises NSException.
            let players = [processed, reference]
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while players.contains(where: { $0.status == .unknown || $0.currentItem?.status == .unknown }) {
                if Task.isCancelled || ContinuousClock.now >= deadline ||
                    players.contains(where: { $0.status == .failed || $0.currentItem?.status == .failed }) { break }
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
            }
            guard !Task.isCancelled, let self, seekToken == token else { return }
            guard players.allSatisfy({ $0.status == .readyToPlay && $0.currentItem?.status == .readyToPlay }) else {
                playing = false; seekTask = nil; error = L10n.text("compare.playback_failed")
                return
            }
            let first = await processed.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
            guard !Task.isCancelled else { return }
            let second = await reference.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
            guard seekToken == token, !Task.isCancelled else { return }
            seekTask = nil
            guard first && second, players.allSatisfy({ $0.status == .readyToPlay && $0.currentItem?.status == .readyToPlay }) else {
                playing = false
                error = L10n.text("compare.playback_failed")
                return
            }
            error = nil
            if play && playing {
                let host = CMClockGetTime(CMClockGetHostTimeClock()) + Self.time(0.09)
                for player in [reference, processed] { player.setRate(1, time: time, atHostTime: host) }
            }
        }
    }

    func step(_ forward: Bool) {
        guard let times = sample?.times, let first = times.first, let last = times.last else { return }
        seek(forward ? times.first(where: { $0 > position + 0.0000001 }) ?? last :
                        times.last(where: { $0 < position - 0.0000001 }) ?? first)
    }

    private func releaseObservers() {
        if let observer { processed.removeTimeObserver(observer) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        observer = nil; endObserver = nil
    }

    func close() {
        generation = UUID()
        prepareTask?.cancel(); prepareTask = nil
        releaseObservers(); pause()
        reference.replaceCurrentItem(with: nil)
        processed.replaceCurrentItem(with: nil)
        original = nil; sample = nil; previous = nil
        loading = false; position = 0; comparingRenders = false
    }
}
