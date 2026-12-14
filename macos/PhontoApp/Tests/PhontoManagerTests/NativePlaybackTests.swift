import AVKit
import Foundation
import Observation
import SwiftUI
import Darwin
import Testing
import PhontoCore
@testable import PhontoManager

private struct PlaybackMovie {
    let directory: URL
    let url: URL
    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("phonto-playback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("test.mp4")
        let source = try #require(Bundle.module.url(forResource: "solid-4s", withExtension: "mp4"))
        try FileManager.default.copyItem(at: source, to: url)
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}

@MainActor private func eventually(_ predicate: () -> Bool, timeout: TimeInterval = 3) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if predicate() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return predicate()
}

@MainActor private func prepare(_ controller: PreviewController, url: URL, edit: ClipEdit) async throws -> AVPlayer {
    controller.load(url, edit: edit, autoplay: false)
    let player = try #require(controller.player)
    #expect(await eventually { player.currentItem?.status == .readyToPlay && !controller.isSeeking })
    return player
}

@MainActor private final class EndEvents { var count = 0 }

private final class NativeRegressionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

@MainActor private final class NativeHostingBudget {
    var updates = 0
    var exceeded = false
    var view: AVPlayerView?
    func permitUpdate() -> Bool {
        updates += 1
        if updates > 64 { exceeded = true; return false }
        return true
    }
}

/// Instrument only the adapter boundary, not a copy of registration logic. The
/// actual production coordinator runs under SwiftUI's observation tracking.
/// Returning after 64 updates lets an old feedback bug fail without hanging the
/// main actor (where an ordinary async timeout would be unable to fire).
@MainActor private struct BoundedNativeTrimAdapter: NSViewRepresentable {
    let parent: NativeTrimPlayerView
    let budget: NativeHostingBudget
    let revision: Int
    func makeCoordinator() -> NativeTrimPlayerView.Coordinator { parent.makeCoordinator() }
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        budget.view = view
        if budget.permitUpdate() { context.coordinator.update(parent: parent, view: view) }
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {
        if budget.permitUpdate() { context.coordinator.update(parent: parent, view: view) }
    }
    static func dismantleNSView(_ view: AVPlayerView, coordinator: NativeTrimPlayerView.Coordinator) {
        coordinator.invalidate(view: view)
        view.player = nil
    }
}

@MainActor @Observable private final class NativeHostingState {
    var draft: VideoDraft
    var revision = 0
    init(url: URL) { draft = VideoDraft(url: url, duration: 4, width: 1080, height: 1920) }
}

@MainActor private struct NativeHostingFixture: View {
    let controller: PreviewController
    let state: NativeHostingState
    let budget: NativeHostingBudget
    var body: some View {
        VStack {
            RatioPreviewFrame(videoSize: controller.presentationSize ?? CGSize(width: state.draft.width, height: state.draft.height)) {
                BoundedNativeTrimAdapter(
                    parent: NativeTrimPlayerView(controller: controller, draft: state.draft, requestID: 0,
                                                 mayBegin: { true }, activityChanged: { _ in },
                                                 readinessChanged: { _ in }, reviewed: { _, _ in }),
                    budget: budget, revision: state.revision)
            }
            Text("\(controller.playbackSpeed)× · \(state.revision)")
        }.padding(20)
            .onChange(of: state.draft.edit) { _, edit in controller.update(edit) }
    }
}

private func testProcessFootprint() -> UInt64? {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? info.phys_footprint : nil
}

// These tests share AppKit's main run loop and AVFoundation decoding resources.
// Serialize whole async cases, not only individual MainActor resumptions, and
// run this suite in its own process in check.sh. Each case retains its original
// readiness deadline and its within-controller/concurrent-callback assertions.
@Suite(.serialized)
@MainActor
struct NativePlaybackTests {
    @Test @MainActor func allNativeSpeedsWriteDraftSynchronouslyWhilePausedAndDoNotRewind() async throws {
        let movie = try PlaybackMovie(); defer { movie.remove() }
        let controller = PreviewController(); defer { controller.stop() }
        var draft = VideoDraft(url: movie.url, duration: 4, width: 32, height: 32)
        controller.onPlaybackSpeedChanged = { draft.edit.speed = $0 }
        let player = try await prepare(controller, url: movie.url, edit: draft.edit)
        let view = AVPlayerView(); controller.register(view)
        await player.seek(to: CMTime(seconds: 2, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        for speed in ClipEdit.speeds {
            let option = try #require(view.speeds.first { $0.rate == Float(speed) })
            view.selectSpeed(option)
            // No Task.yield: immediate confirmation must capture the native choice.
            #expect(draft.edit.speed == speed)
            #expect(controller.playbackSpeed == speed)
            let args = BackendArguments.install(draft)
            if speed != 1 {
                let index = try #require(args.firstIndex(of: "--speed"))
                #expect(Double(args[index + 1]) == speed)
            }
            #expect(player.rate == 0)
            #expect(abs(player.currentTime().seconds - 2) < 0.02)
        }
        player.rate = -1
        player.pause()
        #expect(draft.edit.speed == 2 && controller.playbackSpeed == 2)
        #expect(view.controlsStyle == .inline && !view.updatesNowPlayingInfoCenter)
    }

    @Test @MainActor func nativeSpeedWhilePlayingDoesNotSeekAndPauseWinsOverPendingSeek() async throws {
        let movie = try PlaybackMovie(); defer { movie.remove() }
        let controller = PreviewController(); defer { controller.stop() }
        let player = try await prepare(controller, url: movie.url, edit: ClipEdit(end: 4))
        let view = AVPlayerView(); controller.register(view)
        await player.seek(to: CMTime(seconds: 2, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        player.play()
        for speed in ClipEdit.speeds {
            let before = player.currentTime().seconds
            view.selectSpeed(try #require(view.speeds.first { $0.rate == Float(speed) }))
            #expect(player.defaultRate == Float(speed))
            #expect(player.rate == Float(speed))
            #expect(player.currentTime().seconds >= before - 0.02)
        }
        controller.update(ClipEdit(start: 1, end: 3, speed: 0.5))
        #expect(controller.isSeeking)
        player.pause() // Native pause before the app's seek completion reaches MainActor.
        #expect(await eventually { !controller.isSeeking })
        #expect(player.rate == 0 && player.defaultRate == 0.5)
        await player.seek(to: CMTime(seconds: 3, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: player.currentItem)
        try? await Task.sleep(for: .milliseconds(120))
        #expect(player.rate == 0 && abs(player.currentTime().seconds - 3) < 0.03)
    }

    @Test @MainActor func pausedScrubbingInspectsSourceThenPlayReturnsToSelectionAndLoops() async throws {
        let movie = try PlaybackMovie(); defer { movie.remove() }
        let controller = PreviewController(); defer { controller.stop() }
        let player = try await prepare(controller, url: movie.url, edit: ClipEdit(start: 1, end: 1.6, speed: 2))
        let view = AVPlayerView(); controller.register(view)
        await player.seek(to: CMTime(seconds: 3.2, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try? await Task.sleep(for: .milliseconds(140))
        #expect(player.rate == 0 && abs(player.currentTime().seconds - 3.2) < 0.03)
        player.play()
        #expect(await eventually { player.currentTime().seconds >= 1 && player.currentTime().seconds < 1.6 })
        var previous = player.currentTime().seconds
        let looped = await eventually({
            let now = player.currentTime().seconds
            defer { previous = now }
            return now + 0.08 < previous
        }, timeout: 2)
        if !looped { Issue.record("Loop did not advance: time=\(player.currentTime().seconds), rate=\(player.rate), default=\(player.defaultRate), seeking=\(controller.isSeeking), status=\(player.timeControlStatus.rawValue), timebase=\(String(describing: player.currentItem?.timebase.map { CMTimebaseGetRate($0) }))") }
        #expect(player.rate == 2 && player.defaultRate == 2)
        player.pause()
        let pausedAt = player.currentTime().seconds
        try? await Task.sleep(for: .milliseconds(180))
        #expect(player.rate == 0 && abs(player.currentTime().seconds - pausedAt) < 0.03)
    }

    @Test @MainActor func trimRestoresPausedSnapshotAndOldPlayerCannotChangeNewDraft() async throws {
        let movie = try PlaybackMovie(); defer { movie.remove() }
        let controller = PreviewController(); defer { controller.stop() }
        let original = ClipEdit(start: 0.5, end: 3, speed: 0.5)
        let player = try await prepare(controller, url: movie.url, edit: original)
        let view = AVPlayerView(); controller.register(view)
        controller.suspendForNativeTrim()
        #expect(controller.isNativeTrimming && player.actionAtItemEnd == .pause)
        view.selectSpeed(try #require(view.speeds.first { $0.rate == 2 }))
        player.currentItem?.forwardPlaybackEndTime = CMTime(seconds: 2, preferredTimescale: 600)
        #expect(controller.playbackSpeed == 0.5)
        controller.resumeAfterNativeTrim(original)
        #expect(await eventually { !controller.isSeeking })
        #expect(player.rate == 0 && player.defaultRate == 0.5)
        #expect(view.selectedSpeed?.rate == 0.5 && player.actionAtItemEnd == .none)
        #expect(player.currentItem?.forwardPlaybackEndTime.seconds == 3)
        #expect(player.currentItem?.reversePlaybackEndTime.seconds == 0.5)
        let oldItem = player.currentItem
        controller.load(movie.url, edit: ClipEdit(end: 4, speed: 1.5), autoplay: false)
        player.defaultRate = 2
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: oldItem)
        #expect(await eventually { !controller.isSeeking })
        #expect(controller.playbackSpeed == 1.5 && controller.player?.rate == 0)
    }

    @Test @MainActor func repeatedNativeRegistrationDoesNotInvalidateObservationOrWriteDefaultRate() async throws {
        let movie = try PlaybackMovie(); defer { movie.remove() }
        let controller = PreviewController(); defer { controller.stop() }
        let player = try await prepare(controller, url: movie.url, edit: ClipEdit(end: 4, speed: 0.5))
        let view = AVPlayerView()
        controller.register(view)
        let invalidations = NativeRegressionCounter(), rateNotifications = NativeRegressionCounter()
        let observer = player.observe(\.defaultRate, options: [.new]) { _, _ in rateNotifications.increment() }
        defer { observer.invalidate(); controller.unregister(view); view.player = nil }
        withObservationTracking {
            controller.register(view)
            // Include the synchronous KVO handler's reads in the same tracking scope.
            // Private programmatic guards must not become view dependencies.
            controller.synchronizePlaybackSpeed()
        } onChange: {
            invalidations.increment()
        }
        for _ in 0..<100 { controller.register(view) }
        #expect(invalidations.value == 0)
        #expect(rateNotifications.value == 0)
        #expect(player.defaultRate == 0.5 && view.selectedSpeed?.rate == 0.5)
    }

    @Test @MainActor func actualSwiftUIHostingSettlesWithinRegistrationBudget() async throws {
        LayoutTestSupport.prepareApplication()
        let movie = try PlaybackMovie(); defer { movie.remove() }
        let controller = PreviewController()
        let state = NativeHostingState(url: movie.url)
        state.draft.edit.speed = 0.5
        controller.onPlaybackSpeedChanged = { state.draft.edit.speed = $0 }
        let budget = NativeHostingBudget()
        let host = NSHostingView(rootView: NativeHostingFixture(controller: controller, state: state, budget: budget))
        host.sizingOptions = []
        host.frame = CGRect(x: 0, y: 0, width: 560, height: 600)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            controller.onPlaybackSpeedChanged = nil
            controller.stop()
            window.contentView = nil
            budget.view = nil
            window.close()
        }
        host.layoutSubtreeIfNeeded()
        controller.load(movie.url, edit: state.draft.edit, autoplay: false)
        let player = try #require(controller.player)
        #expect(await eventually {
            host.layoutSubtreeIfNeeded()
            return player.currentItem?.status == .readyToPlay && !controller.isSeeking
        })
        for _ in 0..<5 { try await Task.sleep(for: .milliseconds(40)); host.layoutSubtreeIfNeeded() }
        #expect(!budget.exceeded, "Initial hosting exceeded the 64-update safety budget")
        let view = try #require(budget.view)
        let initialUpdates = budget.updates
        let baselineMemory = testProcessFootprint()
        let notifications = NativeRegressionCounter()
        let observer = player.observe(\.defaultRate, options: [.new]) { _, _ in notifications.increment() }
        defer { observer.invalidate() }
        for _ in 0..<12 {
            state.revision += 1
            host.layoutSubtreeIfNeeded()
            await Task.yield()
        }
        try await Task.sleep(for: .milliseconds(160))
        host.layoutSubtreeIfNeeded()
        #expect(budget.updates > initialUpdates, "Fixture did not exercise updateNSView")
        #expect(budget.updates - initialUpdates <= 24, "A small number of view changes caused cascading registration updates")
        #expect(notifications.value == 0, "Unchanged hosting updates wrote player.defaultRate")
        let unchangedRateNotifications = notifications.value

        // Real native selection followed by immediate output-argument capture.
        view.selectSpeed(try #require(view.speeds.first { $0.rate == 2 }))
        #expect(state.draft.edit.speed == 2)
        let arguments = BackendArguments.install(state.draft)
        let speedIndex = try #require(arguments.firstIndex(of: "--speed"))
        #expect(arguments[speedIndex + 1] == "2.0")
        host.layoutSubtreeIfNeeded()
        player.play()
        player.pause() // The same public action used by native mouse/keyboard pause.
        window.setContentSize(NSSize(width: 720, height: 600))
        host.layoutSubtreeIfNeeded()
        let afterActions = budget.updates
        for _ in 0..<5 { try await Task.sleep(for: .milliseconds(40)); host.layoutSubtreeIfNeeded() }
        #expect(!budget.exceeded)
        #expect(budget.updates - afterActions <= 8, "Hosting did not settle after speed/pause/resize")
        #expect(player.rate == 0 && player.defaultRate == 2)
        // Process memory includes AVFoundation and system caches, so it remains
        // diagnostic only. Update budgets and no-op KVO are strict.
        let memoryDiagnostic: String
        if let baselineMemory, let finalMemory = testProcessFootprint() {
            memoryDiagnostic = "\(finalMemory > baselineMemory ? finalMemory - baselineMemory : 0) bytes"
        } else { memoryDiagnostic = "unavailable" }
        print("Native hosting regression: updates=\(budget.updates), defaultRate no-op notifications=\(unchangedRateNotifications), footprintGrowth=\(memoryDiagnostic)")
    }

    @Test
    @MainActor func fragmentedMovieNaturalEndLoopsWithoutMatchingDeclaredDuration() async throws {
        let source = try #require(Bundle.module.url(forResource: "fragmented-duration", withExtension: "mp4"))
        let controller = PreviewController(); defer { controller.stop() }
        controller.load(source, autoplay: false)
        let player = try #require(controller.player)
        #expect(await eventually { player.currentItem?.status == .readyToPlay && !controller.isSeeking })
        let item = try #require(player.currentItem)
        let events = EndEvents()
        let observer = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { _ in
            MainActor.assumeIsolated { events.count += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let view = AVPlayerView(); controller.register(view)
        view.selectSpeed(try #require(view.speeds.first { $0.rate == 2 }))
        await player.seek(to: CMTime(seconds: 3.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        player.play()
        #expect(await eventually({ events.count >= 2 && player.currentTime().seconds < 1 }, timeout: 12))
        #expect(player.rate == 2 && controller.playbackSpeed == 2)
    }

    @Test
    @MainActor func previewTimelineIsTruncatedToTheProbedDurationForOverstatedContainers() async throws {
        // fragmented-duration.mp4 declares about 8 s but only holds 4.08 s of samples;
        // the trim bar must not offer the phantom tail.
        let source = try #require(Bundle.module.url(forResource: "fragmented-duration", withExtension: "mp4"))
        let controller = PreviewController(); defer { controller.stop() }
        controller.load(source, edit: ClipEdit(end: 4.08), trackStart: 0, duration: 4.08, autoplay: false)
        let player = try #require(controller.player)
        #expect(await eventually({ controller.isTimelineReady && player.currentItem?.status == .readyToPlay && !controller.isSeeking }, timeout: 6))
        let item = try #require(player.currentItem)
        #expect(abs(item.duration.seconds - 4.08) < 0.05, "\(item.duration.seconds)")
        #expect(controller.timelineOffset == 0)
        #expect(item.forwardPlaybackEndTime.isNumeric && abs(item.forwardPlaybackEndTime.seconds - 4.08) < 0.001)

        // A container whose declared length matches keeps the plain URL item.
        let movie = try PlaybackMovie(); defer { movie.remove() }
        let plain = PreviewController(); defer { plain.stop() }
        plain.load(movie.url, edit: ClipEdit(end: 4), trackStart: 0, duration: 4, autoplay: false)
        let plainPlayer = try #require(plain.player)
        #expect(await eventually({ plain.isTimelineReady && plainPlayer.currentItem?.status == .readyToPlay }, timeout: 6))
        #expect(plainPlayer.currentItem?.asset is AVURLAsset)
    }

    @Test @MainActor func shortenedPreviewPreservesAudioAndPausedSpeed() async throws {
        let source = try #require(Bundle.module.url(forResource: "audio-tail", withExtension: "mp4"))
        let original = AVURLAsset(url: source)
        #expect(try await original.loadTracks(withMediaType: .audio).count == 1)
        let controller = PreviewController(); defer { controller.stop() }
        controller.load(source, edit: ClipEdit(start: 0.25, end: 0.75, speed: 0.5), duration: 1, autoplay: false)
        #expect(await eventually({ controller.isTimelineReady && !controller.isSeeking }, timeout: 6))
        let player = try #require(controller.player)
        let asset = try #require(player.currentItem?.asset)
        #expect(try await asset.loadTracks(withMediaType: .audio).count == 1)
        #expect(abs(try await asset.load(.duration).seconds - 1) < 0.05)
        #expect(player.rate == 0 && player.defaultRate == 0.5 && controller.playbackSpeed == 0.5)
        #expect(abs(player.currentTime().seconds - 0.25) < 0.05)
    }

    @Test @MainActor func invalidPreviewTimelineStaysUnavailableAndOldFailureCannotReplaceNewMedia() async throws {
        let controller = PreviewController(); defer { controller.stop() }
        let absent = URL(fileURLWithPath: "/tmp/phonto-nonexistent-\(UUID().uuidString).mp4")
        controller.load(absent, edit: ClipEdit(end: 1), duration: 1, autoplay: false)
        #expect(await eventually({ controller.timelineFailure != nil }, timeout: 6))
        #expect(!controller.isTimelineReady)
        let movie = try PlaybackMovie(); defer { movie.remove() }
        controller.load(absent, edit: ClipEdit(end: 1), duration: 1, autoplay: false)
        controller.load(movie.url, edit: ClipEdit(end: 4), duration: 4, autoplay: false)
        #expect(await eventually({ controller.isTimelineReady && controller.player?.currentItem?.status == .readyToPlay }, timeout: 6))
        #expect(controller.timelineFailure == nil)
    }

    @Test @MainActor func failedTimelineEndsPendingNativeTrimReadinessWithoutTimeoutMessage() async throws {
        let movie = try PlaybackMovie(); defer { movie.remove() }
        let controller = PreviewController(); defer { controller.stop() }
        controller.load(movie.url, edit: ClipEdit(end: 4), duration: -1, autoplay: false)
        var waiting = true
        var messages: [String] = []
        let parent = NativeTrimPlayerView(controller: controller,
            draft: VideoDraft(url: movie.url, duration: 4, width: 640, height: 360), requestID: 1,
            mayBegin: { true }, activityChanged: { _ in }, readinessChanged: { waiting = $0 },
            reviewed: { _, message in if let message { messages.append(message) } })
        let coordinator = parent.makeCoordinator()
        let view = AVPlayerView()
        coordinator.update(parent: parent, view: view)
        defer { coordinator.invalidate(view: view) }
        #expect(await eventually({ controller.timelineFailure != nil && !waiting }, timeout: 1))
        #expect(messages.isEmpty)
    }
}
