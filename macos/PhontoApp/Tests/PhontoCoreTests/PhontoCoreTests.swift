import Foundation
import Testing
@testable import PhontoCore

func expectedText(_ english: String, _ chinese: String) -> String {
    AppLanguage.current == .english ? english : chinese
}

private func draft(_ path: String = "/tmp/原片 ' $(no shell).mov") -> VideoDraft {
    VideoDraft(url: URL(fileURLWithPath: path), duration: Double(901) / 150, width: 1920, height: 1080, trackStart: 2)
}

@Test func argumentsPreserveLiteralPathsAndNativeDefaultIdentity() {
    let value = draft()
    let args = BackendArguments.install(value)
    #expect(args[1] == value.url.path)
    #expect(!args.contains("--end"))
    #expect(!args.contains("--start"))
    #expect(args.contains("--if-exists"))
    #expect(value.trackStart == 2)
    var edited = value
    edited.edit = ClipEdit(start: 1.125, end: 5.75, speed: 0.5)
    let changed = BackendArguments.install(edited)
    #expect(changed.contains("1.125"))
    #expect(changed.contains("5.75"))
    #expect(changed.contains("0.5"))
    #expect(changed[changed.firstIndex(of: "--name")! + 1] == edited.displayName)
    var speedOnly = value
    speedOnly.edit.speed = 0.5
    let speedArgs = BackendArguments.install(speedOnly)
    #expect(!speedArgs.contains("--end"))
    #expect(Double(BackendArguments.number(value.duration)) == value.duration)
    #expect(!BackendArguments.probe(speedOnly.url, edit: speedOnly.edit, endIsFullLength: true).contains("--end"))
}

@Test func editingKeepsTheOriginalTitleAndRespectsManualNames() {
    var value = draft()
    #expect(value.displayName == value.name)
    value.edit.speed = 0.5
    #expect(value.displayName == value.name)
    value.name = "我自己的名字"; value.nameWasEdited = true
    value.edit.start = 1
    #expect(value.displayName == "我自己的名字")
}

@Test func rangeValidationAndDuration() {
    #expect(ClipEdit(start: 2, end: 6, speed: 0.5).outputDuration == 8)
    #expect(!ClipEdit(start: 3, end: 2, speed: 1).isValid(duration: 8))
    #expect(!ClipEdit(start: -1, end: 2, speed: 1).isValid(duration: 8))
    #expect(!ClipEdit(start: 0, end: 9, speed: 1).isValid(duration: 8))
    #expect(!ClipEdit(start: 0, end: .nan, speed: 1).isValid(duration: 8))
    #expect(!ClipEdit(start: 0, end: 4, speed: 0).isValid(duration: 8))
}

@Test func recoveryRequiresSeparatePreviewAndApplyArguments() {
    #expect(BackendArguments.restore(id: "txn-test", dryRun: true) == ["restore-lockscreen-backup", "txn-test", "--dry-run", "--json"])
    #expect(BackendArguments.restore(id: "txn-test", dryRun: false) == ["restore-lockscreen-backup", "txn-test", "--json"])
}

@Test func protocolRequiresVersionAndPreservesUnknownFields() throws {
    let event = try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"list","items":[],"backend_state":"ready","future_field":true}"#.utf8))
    #expect(event.items?.isEmpty == true)
    #expect(throws: (any Error).self) { try BackendEvent.decode(Data(#"{"version":2,"type":"result"}"#.utf8)) }
    #expect(throws: (any Error).self) { try BackendEvent.decode(Data(#"{"version":1,"type":"mystery"}"#.utf8)) }
}

@Test func queueSerializesAndOnlyDeduplicatesActiveJobs() {
    var queue = ImportQueue()
    let first = ImportJob(draft: draft(), variantID: "a")
    queue.append(first)
    queue.append(ImportJob(draft: draft(), variantID: "a"))
    #expect(queue.jobs[1].status == .skipped)
    #expect(queue.beginNext()?.id == first.id)
    #expect(queue.beginNext() == nil)
    queue.finish(id: first.id)
    // A removed system entry may be imported again in the same app session.
    queue.append(ImportJob(draft: draft(), variantID: "a"))
    #expect(queue.jobs.last?.status == .waiting)
    #expect(queue.beginNext() != nil)
}

@Test func ordinaryFailureContinuesButCatalogConflictPauses() {
    var queue = ImportQueue()
    queue.append(ImportJob(draft: draft(), variantID: "a"))
    queue.append(ImportJob(draft: draft(), variantID: "b"))
    queue.append(ImportJob(draft: draft(), variantID: "c"))
    let first = queue.beginNext()!
    queue.finish(id: first.id, failure: BackendFailure(code: "encoding_failed", message: "failure"))
    #expect(!queue.paused)
    let second = queue.beginNext()!
    queue.finish(id: second.id, failure: BackendFailure(code: "catalog_changed", message: "conflict"))
    #expect(queue.paused)
    #expect(queue.beginNext() == nil)
    #expect(queue.pendingCount == 1)
}

@Test func queueProgressTracksTheRunningJobAfterFinishedRowsAreRemovedOrJobsReplaced() {
    var queue = ImportQueue()
    let first = ImportJob(draft: draft(), variantID: "first")
    let second = ImportJob(draft: draft(), variantID: "second")
    queue.append(first); queue.append(second)
    #expect(queue.beginNext()?.id == first.id)
    queue.finish(id: first.id)
    #expect(queue.beginNext()?.id == second.id)
    queue.clearFinished()
    queue.progress(id: second.id, stage: "encoding", fraction: 0.4)
    #expect(queue.jobs.count == 1 && queue.jobs[0].id == second.id && queue.jobs[0].progress == 0.4)
    queue.progress(id: first.id, stage: "late", fraction: 1)
    #expect(queue.jobs[0].stage == "encoding")
    var replacement = ImportJob(draft: draft(), variantID: "replacement")
    replacement.status = .running
    queue.jobs = [replacement]
    queue.progress(id: second.id, stage: "obsolete", fraction: 1)
    queue.progress(id: replacement.id, stage: "current", fraction: 0.8)
    #expect(queue.jobs[0].stage == "current" && queue.jobs[0].progress == 0.8)
    queue.finish(id: replacement.id)
    #expect(!queue.hasRunning && queue.jobs[0].status == .imported)
}

@Test func stopOnlyCancelsWaitingJobsAndLateProgressIsIgnored() {
    var queue = ImportQueue()
    queue.append(ImportJob(draft: draft(), variantID: "a"))
    queue.append(ImportJob(draft: draft(), variantID: "b"))
    let running = queue.beginNext()!
    queue.clearPending()
    #expect(queue.hasRunning)
    #expect(queue.jobs[1].status == .cancelled)
    queue.finish(id: running.id)
    queue.progress(id: running.id, stage: "late event", fraction: 0.1)
    #expect(queue.jobs[0].stage == expectedText("Added to System Wallpapers", "已加入系统壁纸"))
}

func withHelper(_ script: String, body: (BackendClient) async throws -> Void) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("phonto-gui-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let helper = directory.appendingPathComponent("test-helper")
    try Data(("#!/bin/sh\n" + script).utf8).write(to: helper)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
    try await body(BackendClient(executable: helper))
}

@Test(.timeLimit(.minutes(1))) func processDrainsLargeStderrWithoutDeadlock() async throws {
    try await withHelper("""
    printf '%s\\n' '{"version":1,"type":"progress","stage":"preparing","fraction":0}'
    i=0
    while [ "$i" -lt 8000 ]; do
      printf 'diagnostic output to fill the standard error pipe\\n' >&2
      i=$((i+1))
    done
    printf '%s\\n' '{"version":1,"type":"result","command":"install","status":"imported","asset_id":"a"}'
    """) { client in
        let result = try await client.run([BackendCommand.install.executableArgument], expectedCommand: "install")
        #expect(result.status == "imported")
    }
}

@Test(.timeLimit(.minutes(1))) func malformedTrailingOutputAndDuplicateTerminalAreRejected() async throws {
    for tail in ["", "garbage", #"{"version":1,"type":"result","command":"list","items":[]}"#] {
        try await withHelper("""
        printf '%s\\n' '{"version":1,"type":"result","command":"list","items":[]}'
        printf '%s\\n' '\(tail)'
        """) { client in
            for typed in [false, true] {
                do {
                    if typed { _ = try await client.run([BackendCommand.list.executableArgument], command: .list) }
                    else { _ = try await client.run([BackendCommand.list.executableArgument], expectedCommand: "list") }
                    Issue.record("Invalid output accepted")
                } catch let error as BackendFailure { #expect(error.code == "protocol_error") }
            }
        }
    }
}

@Test(.timeLimit(.minutes(1))) func structuredErrorCodeControlsRecoveryAndNonzeroResultIsFailure() async throws {
    try await withHelper("""
    printf '%s\\n' '{"version":1,"type":"error","code":"recovery_required","message":"恢复事务","backup_id":"txn-test"}'
    exit 1
    """) { client in
        do { _ = try await client.run([BackendCommand.install.executableArgument], expectedCommand: "install"); Issue.record("Expected error") }
        catch let error as BackendFailure {
            #expect(error.pausesQueue)
            #expect(error.backupID == "txn-test")
        }
    }
    try await withHelper("""
    printf '%s\\n' '{"version":1,"type":"result","command":"install","status":"imported"}'
    exit 1
    """) { client in
        do { _ = try await client.run([BackendCommand.install.executableArgument], expectedCommand: "install"); Issue.record("Nonzero exit accepted") }
        catch let error as BackendFailure { #expect(error.code == "protocol_error") }
    }
}

@Test func failureDetailIsOptionalAndQueueShowsItBeforeTheTechnicalMessage() throws {
    let plain = try BackendEvent.decode(Data(#"{"version":1,"type":"error","code":"validation_failed","message":"tech","backup_id":null}"#.utf8))
    #expect(plain.detail == nil)
    let detailed = try BackendEvent.decode(Data(#"{"version":1,"type":"error","code":"validation_failed","message":"tech","detail":"中文原因","backup_id":null}"#.utf8))
    #expect(detailed.detail == "中文原因")
    var queue = ImportQueue()
    queue.append(ImportJob(draft: draft(), variantID: "a"))
    let first = queue.beginNext()!
    queue.finish(id: first.id, failure: BackendFailure(code: "validation_failed", message: "tech", detail: "中文原因"))
    #expect(queue.jobs[0].failureDetail == "中文原因")
    #expect(queue.jobs[0].stage == BackendFailure(code: "validation_failed", message: "tech").userMessage)
    queue.append(ImportJob(draft: draft(), variantID: "b"))
    let second = queue.beginNext()!
    queue.finish(id: second.id, failure: BackendFailure(code: "internal_error", message: "raw chain"))
    #expect(queue.jobs[1].failureDetail == "raw chain")
}

@Test(.timeLimit(.minutes(1))) func helperErrorCarriesDetailAndStderrDiagnostics() async throws {
    try await withHelper("""
    printf 'diag line 1\\n' >&2
    printf 'diag line 2\\n' >&2
    printf '%s\\n' '{"version":1,"type":"error","code":"validation_failed","message":"tech","detail":"中文原因","backup_id":null}'
    exit 1
    """) { client in
        do { _ = try await client.run([BackendCommand.install.executableArgument], expectedCommand: "install"); Issue.record("Expected error") }
        catch let error as BackendFailure {
            #expect(error.code == "validation_failed")
            #expect(error.detail == "中文原因")
            #expect(error.diagnostics?.contains("diag line 2") == true)
        }
    }
}

@Test func usageLabelsNameTheSlotThatStillReferencesAnEntry() throws {
    func item(_ selection: String, _ contexts: [[String: String]]) throws -> WallpaperItem {
        let json: [String: Any] = ["id": "x", "name": "x", "thumbnail_path": NSNull(), "video_path": NSNull(),
                                   "resource_state": "ready", "selection": selection, "selection_contexts": contexts,
                                   "can_delete": selection == "not_selected", "delete_block_reason": NSNull(),
                                   "can_rename": true, "rename_block_reason": NSNull()]
        return try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: json))
    }
    #expect(try item("not_selected", []).usageLabel == nil)
    #expect(try item("selected", [["slot": "desktop", "scope": "system_default"]]).usageLabel == expectedText("Selected in Settings: Desktop and Lock Screen", "系统配置已选择：桌面与锁屏"))
    #expect(try item("selected", [["slot": "screen_saver", "scope": "all_spaces"]]).usageLabel == expectedText("Selected in Settings: Screen Saver", "系统配置已选择：屏幕保护程序"))
    #expect(try item("selected", [["slot": "desktop", "scope": "system_default"], ["slot": "screen_saver", "scope": "system_default"]]).usageLabel == expectedText("Selected in Settings: Desktop and Screen Saver", "系统配置已选择：桌面与屏幕保护程序"))
    #expect(try item("selected", [["slot": "unknown", "scope": "unknown"]]).usageLabel == expectedText("Selected in Settings", "系统配置已选择"))
    #expect(try item("selected", [["slot": "screen_saver", "scope": "system_default"]]).usageGuidance.contains(expectedText("Screen Saver", "屏幕保护程序")))
    #expect(try item("selected", [["slot": "desktop", "scope": "system_default"]]).usageGuidance.contains(expectedText("Wallpaper", "壁纸")))
    // An older helper without the field still decodes and keeps the generic label.
    let legacy = try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject:
        ["id": "x", "name": "x", "resource_state": "ready", "selection": "selected", "can_delete": false]))
    #expect(legacy.selectionContexts.isEmpty && legacy.usageLabel == expectedText("Selected in Settings", "系统配置已选择"))
}

@Test func legacyTidyingRemainsReadableButNewGUIImportsIgnoreHiddenTidying() throws {
    var value = draft()
    let args = BackendArguments.install(value)
    #expect(!args.contains("--tidy-frames"))
    #expect(!args.contains("--start"), "a full clip stays implicit")
    #expect(value.displayName == value.name)
    value.nameWasEdited = true
    #expect(value.displayName == value.name)
    #expect(!BackendArguments.probe(value.url, edit: nil, endIsFullLength: true).contains("--tidy-frames"))
    // Import results carry what tidying did; the queue shows it as a summary.
    let event = try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"install","status":"imported","asset_id":"a","backup_id":null,"tidy":{"dropped_frames":600,"output_fps":102.905,"output_seconds":35.11}}"#.utf8))
    let outcome = try #require(event.tidy)
    #expect(outcome.droppedFrames == 600 && abs(outcome.outputFps - 102.905) < 1e-9)
    #expect(outcome.summary == expectedText("Removed duplicate frames: 600. Average output: 102.9 fps.", "已剔除 600 个重复帧，平均输出帧率 102.9 fps"))
    let plain = try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"install","status":"imported","asset_id":"a","backup_id":null,"tidy":null}"#.utf8))
    #expect(plain.tidy == nil)
    var queue = ImportQueue()
    queue.append(ImportJob(draft: value, variantID: "a"))
    let job = queue.beginNext()!
    #expect(!BackendArguments.install(job.draft).contains("--tidy-frames"))
    queue.finish(id: job.id, summary: outcome.summary)
    #expect(queue.jobs[0].summary == outcome.summary && queue.jobs[0].status == .imported)
}

@Test func interpolationIsAnExplicitOptionWithIndependentTitleAndSummary() throws {
    var value = draft()
    value.processing.interpolateFps = 240
    let args = BackendArguments.install(value)
    let rate = try #require(args.firstIndex(of: "--interpolate-fps"))
    #expect(args[rate + 1] == "240")
    #expect(value.displayName == value.name)
    #expect(value.displayName == value.name, "processing options never enter the title")
    let probe = BackendArguments.probe(value.url, edit: nil, endIsFullLength: true, processing: .init(interpolateFps: 120))
    #expect(probe.contains("--interpolate-fps") && probe.contains("120"))
    #expect(!BackendArguments.probe(value.url, edit: nil, endIsFullLength: true).contains("--interpolate-fps"))
    // Results say what rate the output was interpolated to.
    let event = try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"install","status":"imported","asset_id":"a","backup_id":null,"tidy":{"dropped_frames":600,"output_fps":240,"output_seconds":35.1,"interpolated_fps":240}}"#.utf8))
    let outcome = try #require(event.tidy)
    #expect(outcome.interpolatedFps == 240)
    #expect(outcome.summary == expectedText("Removed duplicate frames: 600. Interpolated to 240 fps.", "已剔除 600 个重复帧，插帧至 240 fps"))
    let legacy = try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"install","status":"imported","asset_id":"a","backup_id":null,"tidy":{"dropped_frames":600,"output_fps":102.905,"output_seconds":35.11}}"#.utf8))
    #expect(legacy.tidy?.interpolatedFps == nil)
    #expect(legacy.tidy?.summary == expectedText("Removed duplicate frames: 600. Average output: 102.9 fps.", "已剔除 600 个重复帧，平均输出帧率 102.9 fps"))
}

@Test func frameAnalysisDecodesLegacyRecommendationButDisplaysOnlyFacts() throws {
    let event = try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"diagnose","input_path":"/tmp/v.mp4","duration_seconds":35.11,"nominal_fps":119.994,"width":3840,"height":2160,"display_width":3840,"display_height":2160,"frames":4213,"frame_durations":[{"seconds":0.008333,"count":2696}],"irregular_timing":true,"duplicate_frames":600,"duplicate_ratio":0.142,"effective_fps":102.905,"typical_distance":0.165,"distance_percentiles":[0.007,0.062,0.165,0.234,0.352],"recommend_tidy":true,"temporal_layers":null}"#.utf8))
    let analysis = try FrameAnalysis(event)
    #expect(analysis.frames == 4213 && analysis.duplicateFrames == 600 && analysis.recommendTidy)
    #expect(abs(analysis.effectiveFps - 102.905) < 1e-9 && analysis.irregularTiming)
    #expect(analysis.summary.contains("600") && analysis.summary.contains("14.2"))
    #expect(!analysis.summary.contains(expectedText("recommended", "建议")))
    let clean = try FrameAnalysis(try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"diagnose","input_path":"/tmp/v.mp4","duration_seconds":4,"nominal_fps":24,"width":640,"height":360,"display_width":640,"display_height":360,"frames":96,"frame_durations":[{"seconds":0.041667,"count":95}],"irregular_timing":false,"duplicate_frames":0,"duplicate_ratio":0,"effective_fps":24,"typical_distance":4.8,"distance_percentiles":[4,4.5,4.8,5,5.5],"recommend_tidy":false,"temporal_layers":null}"#.utf8)))
    #expect(!clean.recommendTidy && !clean.summary.contains(expectedText("recommended", "建议")))
    #expect(throws: BackendFailure.self) {
        try FrameAnalysis(try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"diagnose","input_path":"/tmp/v.mp4"}"#.utf8)))
    }
}

@Test func loopSearchCoversTheWholeSelectionUpToThreeMinutes() {
    let url = URL(fileURLWithPath: "/tmp/v.mp4")
    func maxSeconds(_ edit: ClipEdit) -> String? {
        let args = BackendArguments.analyzeLoop(url, edit: edit, interpolateFps: nil)
        guard let index = args.firstIndex(of: "--max-seconds") else { return nil }
        return args[index + 1]
    }
    #expect(maxSeconds(ClipEdit(start: 0, end: 133.6)) == "133.6")
    #expect(maxSeconds(ClipEdit(start: 10, end: 250)) == "180.0")
    #expect(maxSeconds(ClipEdit(start: 2, end: 11)) == "9.0")
}

@Test func selectionSummaryAndAppliedCandidateAreVisible() {
    let edit = ClipEdit(start: 12.5, end: 137.25, speed: 0.5)
    #expect(edit.rangeSummary == expectedText("12.50–137.25 s", "12.50–137.25 秒"))
    let candidate = LoopCandidate(startSeconds: 12.5, endSeconds: 137.25, score: 0.9, frames: 100)
    #expect(candidate.matches(edit))
    #expect(!candidate.matches(ClipEdit(start: 12.5, end: 137.0)))
    #expect(candidate.matches(ClipEdit(start: 12.5000001, end: 137.25)), "microsecond noise still counts as applied")
}

@Test func selectionSeamIsDecodedAndExplained() throws {
    func analysis(_ seam: String) throws -> LoopAnalysis {
        try LoopAnalysis(try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"loop_analysis","input_path":"/tmp/v.mp4","duration_seconds":133.5,"nominal_fps":120,"frames":16026,"candidates":[],"reason":"no_match","selection_seam":\#(seam)}"#.utf8)))
    }
    #expect(try analysis("0.93").selectionSeam == 0.93)
    #expect(LoopAnalysis.seamSummary(try #require(analysis("0.93").selectionSeam)).contains("93%"))
    #expect(LoopAnalysis.seamSummary(try #require(analysis("0.41").selectionSeam)).contains("41%"))
    #expect(try analysis("null").selectionSeam == nil)
}

@Test func probeCarriesTheFrameRateIntoTheDraftSummary() throws {
    let event = try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"probe","input_path":"/tmp/v.mp4","duration_seconds":21.4,"nominal_fps":119.99864,"width":3840,"height":2160,"display_width":3840,"display_height":2160,"track_start_seconds":0,"normalized_edit":{"start_us":0,"end_us":null,"speed_num":1,"speed_den":1,"tidy":false,"interpolate_fps":null},"output_duration_seconds":21.4,"output_fps":119.99864,"source_id":"s","variant_id":"v","exists":false}"#.utf8))
    let video = try PreparedVideo(event)
    #expect(video.nominalFps == 119.99864)
    var draft = VideoDraft(url: URL(fileURLWithPath: "/tmp/v.mp4"), duration: video.duration, width: video.displayWidth,
                           height: video.displayHeight, trackStart: video.trackStart, nominalFps: video.nominalFps)
    #expect(draft.mediaSummary == "3,840 × 2,160 · 120 fps")
    draft = VideoDraft(url: draft.url, duration: 5.5, width: 1920, height: 1080, nominalFps: 23.976)
    #expect(draft.mediaSummary == "1,920 × 1,080 · 23.98 fps")
    draft = VideoDraft(url: draft.url, duration: 5.5, width: 1920, height: 1080)
    #expect(draft.mediaSummary == "1,920 × 1,080")
}

@Test func tidySummaryDistinguishesSynthesizedFramesFromRepackaging() throws {
    func outcome(_ tidy: String) throws -> TidyOutcome {
        try #require(try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"install","status":"imported","asset_id":"a","backup_id":null,"tidy":\#(tidy)}"#.utf8)).tidy)
    }
    let synthesized = try outcome(#"{"dropped_frames":1289,"output_fps":240,"output_seconds":35.1,"interpolated_fps":240,"synthesized_frames":5500}"#)
    #expect(synthesized.synthesizedFrames == 5500)
    #expect(synthesized.summary == expectedText("Removed duplicate frames: 1,289. Interpolated to 240 fps; generated frames: 5,500.", "已剔除 1,289 个重复帧，插帧至 240 fps，生成 5,500 帧"))
    let repackaged = try outcome(#"{"dropped_frames":12,"output_fps":240,"output_seconds":35.1,"interpolated_fps":240,"synthesized_frames":0}"#)
    #expect(repackaged.summary == expectedText("Removed duplicate frames: 12. Packaged at 240 fps without generating intermediate frames.", "已剔除 12 个重复帧，按 240 fps 封装，未生成中间帧"))
    let legacy = try outcome(#"{"dropped_frames":600,"output_fps":240,"output_seconds":35.1,"interpolated_fps":240}"#)
    #expect(legacy.synthesizedFrames == nil)
    #expect(legacy.summary == expectedText("Removed duplicate frames: 600. Interpolated to 240 fps.", "已剔除 600 个重复帧，插帧至 240 fps"))
    let plain = try outcome(#"{"dropped_frames":600,"output_fps":102.9,"output_seconds":35.1,"interpolated_fps":null,"synthesized_frames":null}"#)
    #expect(plain.summary == expectedText("Removed duplicate frames: 600. Average output: 102.9 fps.", "已剔除 600 个重复帧，平均输出帧率 102.9 fps"))
}
