import Foundation
import Testing
@testable import PhontoCore

@Test func turningInterpolationOffClearsHiddenTidyingAndPreservesTheSourceEdit() {
    var draft = VideoDraft(url: URL(fileURLWithPath: "/tmp/source.mov"), duration: 12, width: 1920, height: 1080)
    draft.edit = ClipEdit(start: 3, end: 8, speed: 0.5)
    draft.name = "Selected clip"
    let originalEdit = draft.edit, originalURL = draft.url, originalID = draft.id
    draft.processing.interpolateFps = 240
    draft.processing.interpolateFps = nil
    let arguments = BackendArguments.install(draft)
    #expect(!arguments.contains("--tidy-frames") && !arguments.contains("--interpolate-fps"))
    #expect(arguments == ["install-live-lockscreen", originalURL.path, "--start", "3.0", "--end", "8.0", "--speed", "0.5", "--name", "Selected clip", "--if-exists", "skip", "--json"])
    #expect(draft.loopSearchSettings.interpolateFps == nil)
    let queued = ImportJob(draft: draft, variantID: "variant").draft
    #expect(queued.processing.interpolateFps == nil)
    #expect(queued.url == originalURL && queued.edit == originalEdit && queued.id == originalID)
}

@Test func editingNeverAppendsProcessingDetailsToTheTitle() {
    var draft = VideoDraft(url: URL(fileURLWithPath: "/tmp/原始标题.mp4"), duration: 12, width: 1920, height: 1080)
    for rate in [nil, 60, 120, 240] as [Int?] {
        draft.edit = ClipEdit(start: 3, end: 5, speed: 0.5)
        draft.processing.interpolateFps = rate
        #expect(draft.displayName == "原始标题")
        let arguments = BackendArguments.install(draft)
        let nameIndex = arguments.firstIndex(of: "--name")!
        #expect(arguments[nameIndex + 1] == "原始标题")
    }
    draft.name = "手动 · 240 fps"; draft.nameWasEdited = true
    #expect(draft.displayName == "手动 · 240 fps")
}

@Test func processingBadgesAreIndependentOfTheTitleAndOptionalForLegacyItems() throws {
    func item(_ processing: String) throws -> WallpaperItem {
        try JSONDecoder().decode(WallpaperItem.self, from: Data("""
        {"id":"a","name":"用户 · 插帧 240 fps","resource_state":"ready","selection":"not_selected","can_delete":true,
         "processing":\(processing)}
        """.utf8))
    }
    let recipe = #"{"version":1,"source_duration_seconds":12,"edit":{"start_us":3000000,"end_us":5000000,"speed_num":1,"speed_den":2,"tidy":true,"interpolate_fps":240}}"#
    let processed = try item(recipe)
    #expect(processed.name == "用户 · 插帧 240 fps")
    #expect(processed.processing?.summary == expectedText("Clip 3.00–5.00 s · 0.5× · Interpolate to 240 fps", "片段 3.00–5.00 秒 · 0.5× · 插帧 240 fps"))
    let reloaded = try JSONDecoder().decode(WallpaperItem.self, from: JSONEncoder().encode(processed))
    #expect(reloaded.processing == processed.processing)
    let legacyTidy = try item(recipe.replacingOccurrences(of: "\"interpolate_fps\":240", with: "\"interpolate_fps\":null"))
    #expect(legacyTidy.processing?.summary == expectedText("Clip 3.00–5.00 s · 0.5× · Tidy Frames", "片段 3.00–5.00 秒 · 0.5× · 整理帧"))
    #expect(try item("null").processing == nil)
    #expect(try item(recipe.replacingOccurrences(of: "\"version\":1", with: "\"version\":2")).processing == nil)
    #expect(try item(recipe.replacingOccurrences(of: "\"speed_den\":2", with: "\"speed_den\":0")).processing == nil)
    #expect(try item(recipe.replacingOccurrences(of: "5000000", with: "13000000")).processing == nil)
    #expect(try item(recipe.replacingOccurrences(of: "\"interpolate_fps\":240", with: "\"interpolate_fps\":60")).processing?.edit.interpolateFps == 60)
    #expect(try item(recipe.replacingOccurrences(of: "\"interpolate_fps\":240", with: "\"interpolate_fps\":90")).processing == nil)
    #expect(try item("\"unrecognized\"").processing == nil)
}

@Test func defaultProcessingDoesNotAddAnEmptyBadge() throws {
    let value = try JSONDecoder().decode(ProcessingMetadata.self, from: Data(#"{"version":1,"source_duration_seconds":12,"edit":{"start_us":0,"end_us":null,"speed_num":1,"speed_den":1,"tidy":false,"interpolate_fps":null}}"#.utf8))
    #expect(value.isValid && value.summary == nil)
}

@Test func enhancementPlanMatchesSharedProbeAndSavedAnnotations() throws {
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { root.deleteLastPathComponent() }
    func fixture(_ name: String) throws -> BackendEvent {
        try BackendEvent.decode(Data(contentsOf: root.appendingPathComponent("tests/fixtures/protocol/\(name).json")))
    }
    let video = try PreparedVideo(fixture("probe-enhanced"))
    let plan = try #require(video.output)
    #expect(plan.width == 3840 && plan.height == 2160 && plan.bitrate == 60_000_000)
    var draft = VideoDraft(url: URL(fileURLWithPath: "/tmp/video.mp4"), duration: video.duration,
                           width: video.displayWidth, height: video.displayHeight, nominalFps: video.nominalFps,
                           encodedWidth: video.encodedWidth, encodedHeight: video.encodedHeight, sourceToken: video.sourceToken,
                           resolutionSupport: video.resolutionSupport)
    draft.processing = VideoProcessingOptions(interpolateFps: 120, superResolution: .double, quality: .high)
    #expect(draft.supportsProcessing)
    let original = draft
    let summary = try #require(draft.outputSummary)
    #expect(summary.contains("3840 × 2160 · 120 fps · 60 Mbps"))
    let probe = BackendArguments.probe(draft.url, processing: draft.processing)
    let job = ImportJob(draft: draft, variantID: video.variantID)
    draft.processing = .init()
    let install = BackendArguments.install(job.draft, expectedVariant: job.variantID)
    for args in [probe, install] {
        #expect(args.contains("--super-resolution") && args.contains("quality-2x"))
        #expect(args.contains("--interpolate-fps") && args.contains("120"))
        #expect(args.contains("--quality") && args.contains("high"))
        #expect(!args.contains("--tidy-frames"))
    }
    #expect(install.contains("--expected-variant") && install.contains(video.variantID))
    let token = try #require(video.sourceToken)
    #expect(install.contains("--source-token") && install.contains(token))
    let saved = try #require(fixture("list-enhanced").items?.first?.processing)
    #expect(saved.version == 2 && saved.isValid)
    #expect(saved.summary?.contains(SuperResolution.double.title) == true)
    #expect(saved.summary?.contains(EncodingQuality.high.title) == true)
    #expect(try fixture("check-enhanced").output == plan)
    #expect(original.displayName == draft.displayName && draft.isUnedited)
    #expect(!BackendArguments.install(draft).contains("--super-resolution"))

    let extreme = try PreparedVideo(fixture("probe-extreme"))
    let sixty = try PreparedVideo(fixture("probe-60"))
    #expect(Set([extreme.variantID, sixty.variantID, video.variantID]).count == 3)
    for (prepared, options) in [
        (extreme, VideoProcessingOptions(interpolateFps: 240, superResolution: .double, quality: .extreme)),
        (sixty, VideoProcessingOptions(interpolateFps: 60))
    ] {
        draft.processing = options
        let output = try #require(prepared.output)
        let fps = try #require(options.interpolateFps)
        #expect(prepared.outputFps == Double(fps))
        #expect(output.bitrate == options.quality.targetMbps * 1_000_000)
        let job = ImportJob(draft: draft, variantID: prepared.variantID, confirmedRate: prepared.outputFps)
        #expect(job.estimate?.videoBytes == UInt64(output.bitrate * 6 / 8))
        #expect(job.estimate?.summary.contains("\(output.displayWidth) × \(output.displayHeight) · \(fps) fps") == true)
        let comparison = try #require(ComparisonRequest(draft: draft, start: 0, seconds: 3))
        for arguments in [BackendArguments.probe(draft.url, processing: draft.processing),
                          BackendArguments.comparison(comparison, ticket: UUID()),
                          BackendArguments.install(job.draft, expectedVariant: job.variantID)] {
            #expect(arguments.contains("--interpolate-fps") && arguments.contains(String(fps)))
            #expect(arguments.contains("--quality") == (options.quality == .extreme))
            #expect(arguments.contains("extreme") == (options.quality == .extreme))
        }
    }
}

@Test func outputOptionsNeverMutateSelectionAndCanBeToggledIndependently() {
    var draft = VideoDraft(url: URL(fileURLWithPath: "/tmp/demo.mov"), duration: 6, width: 1280, height: 720,
                           nominalFps: 24, resolutionSupport: .init(available: [.triple, .fastOneAndHalf], model: .ready))
    draft.edit = ClipEdit(start: 1, end: 4, speed: 0.5)
    let selection = draft.edit
    draft.processing.superResolution = .triple
    #expect(draft.outputSummary?.contains("3840 × 2160 · 12 fps · 30 Mbps") == true)
    #expect(!BackendArguments.install(draft).contains("--interpolate-fps"))
    draft.processing.interpolateFps = 240
    draft.processing.quality = .ultra
    #expect(draft.outputSummary?.contains("3840 × 2160 · 240 fps · 120 Mbps") == true)
    draft.processing.superResolution = .off
    #expect(draft.outputSummary?.contains("1280 × 720 · 240 fps · 120 Mbps") == true)
    draft.processing.interpolateFps = nil
    draft.processing.superResolution = .fastOneAndHalf
    #expect(!draft.supportsProcessing && draft.outputSummary == nil)
    draft.processing.superResolution = .quad
    #expect(!draft.supportsProcessing)
    #expect(draft.edit == selection && draft.name == "demo" && draft.processing.quality == .ultra)
}

@Test func replacingAQueuedFileDoesNotDiscardTheNewConfirmation() {
    func job(_ token: String?) -> ImportJob {
        let draft = VideoDraft(url: URL(fileURLWithPath: "/tmp/same.mov"), duration: 4,
                               width: 1920, height: 1080, sourceToken: token)
        return ImportJob(draft: draft, variantID: "same-path-edit")
    }
    var queue = ImportQueue()
    queue.append(job("before"))
    _ = queue.beginNext()
    queue.append(job("after"))
    queue.append(job("after"))
    #expect(queue.jobs.map(\.status) == [.running, .waiting, .skipped])
    queue.finish(id: queue.jobs[0].id, failure: BackendFailure(code: "invalid_input", message: "changed"))
    #expect(queue.beginNext()?.draft.sourceToken == "after")
    var legacy = ImportQueue()
    legacy.append(job(nil)); legacy.append(job(nil))
    #expect(legacy.jobs.last?.status == .skipped)
}

@Test func outputEstimateIncludesBothIndependentFilesAndTemporaryPeak() throws {
    var draft = VideoDraft(url: URL(fileURLWithPath: "/tmp/example.mp4"), duration: 60, width: 3840,
                           height: 2160, nominalFps: 24, averageFps: 16)
    draft.processing.quality = .high
    let estimate = try #require(draft.estimatedOutput())
    #expect(estimate.summary.contains("16 fps · 60 Mbps"))
    #expect(estimate.videoBytes == 450_000_000)
    #expect(estimate.retainedBytes == 900_000_000)
    #expect(estimate.peakBytes == 1_350_000_000)
    #expect(draft.mediaSummary.contains("24") && draft.mediaSummary.contains("16"))
    draft.processing.interpolateFps = 120
    #expect(draft.outputSummary?.contains("120 fps") == true)
    draft.edit = ClipEdit(start: 0.0000002, end: 1.0000013, speed: 1.0000002)
    #expect(draft.estimatedOutput()?.videoBytes == 7_500_008)
    let failure = BackendFailure(code: "io_error", message: "Storage", detailKey: "backend.detail.import_space",
                                 detailArguments: ["required": "5600", "available": "2000"])
    #expect(failure.pausesQueue)
    for language in AppLanguage.allCases {
        let text = try #require(failure.localizedDetail(language: language))
        #expect(text.contains("5600") && text.contains("2000"))
    }
}

@Test func outputChoicesAndFixedRatesFollowTheFinalCodedRaster() throws {
    let all = SuperResolutionSupport(available: SuperResolution.allCases.filter { $0 != .off }, model: .ready)
    let cases: [(Double, Double, [SuperResolution])] = [
        (1280, 720, [.triple]), (1920, 1080, [.double, .fastDouble]),
        (2560, 1440, [.oneAndHalf, .fastOneAndHalf]), (960, 540, []), (1920, 1088, []),
        (3840, 2160, []), (7680, 4320, [])
    ]
    for (w, h, choices) in cases {
        for portrait in [false, true] {
            var draft = VideoDraft(url: URL(fileURLWithPath: "/tmp/rotation.mov"), duration: 8,
                                   width: w, height: h, nominalFps: 24,
                                   encodedWidth: portrait ? h : w, encodedHeight: portrait ? w : h,
                                   resolutionSupport: all)
            #expect(draft.availableResolutions == choices)
            for mode in [.off] + choices {
                for rate: Int? in [nil, 60, 120, 240] {
                    draft.processing = .init(interpolateFps: rate, superResolution: mode)
                    let extreme = rate == 240 && (mode != .off || w == 3840)
                    #expect(draft.availableQualities.contains(.extreme) == extreme)
                    for (quality, mbps) in zip(EncodingQuality.allCases, [30, 60, 120, 160]) {
                        draft.processing.quality = quality
                        let allowed = quality != .extreme || extreme
                        #expect(draft.supportsProcessing == allowed)
                        #expect(draft.estimatedOutput()?.videoBytes == (allowed ? UInt64(mbps * 1_000_000) : nil))
                    }
                }
            }
        }
    }
}

@Test func extremeFollowsNormalizedEncoderCadenceWithoutInterpolation() {
    for (fps, speed, allowed) in [(240.0, 1.0, true), (240, 0.5, false), (120, 1.9999998, true),
                                  (120, 1.999999, false), (239.76, 1, false), (240.00001, 1, true)] {
        var draft = VideoDraft(url: URL(fileURLWithPath: "/tmp/native.mov"), duration: 5,
                               width: 3840, height: 2160, nominalFps: fps, averageFps: 110)
        draft.edit.speed = speed
        draft.processing.quality = .extreme
        #expect(draft.supportsProcessing == allowed)
        #expect(draft.availableQualities.contains(.extreme) == allowed)
        draft.adjustQualityForOutput()
        #expect(draft.processing.quality == (allowed ? .extreme : .ultra))
    }
}
