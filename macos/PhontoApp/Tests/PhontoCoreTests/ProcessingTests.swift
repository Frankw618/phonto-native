import Foundation
import Testing
@testable import PhontoCore

@Test func editingNeverAppendsProcessingDetailsToTheTitle() {
    var draft = VideoDraft(url: URL(fileURLWithPath: "/tmp/原始标题.mp4"), duration: 12, width: 1920, height: 1080)
    for rate in [nil, 120, 240] as [Int?] {
        draft.edit = ClipEdit(start: 3, end: 5, speed: 0.5)
        draft.tidyFrames = true; draft.interpolateFps = rate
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
    #expect(try item("null").processing == nil)
    #expect(try item(recipe.replacingOccurrences(of: "\"version\":1", with: "\"version\":2")).processing == nil)
    #expect(try item(recipe.replacingOccurrences(of: "\"speed_den\":2", with: "\"speed_den\":0")).processing == nil)
    #expect(try item(recipe.replacingOccurrences(of: "5000000", with: "13000000")).processing == nil)
    #expect(try item(recipe.replacingOccurrences(of: "\"interpolate_fps\":240", with: "\"interpolate_fps\":60")).processing == nil)
    #expect(try item("\"unrecognized\"").processing == nil)
}

@Test func defaultProcessingDoesNotAddAnEmptyBadge() throws {
    let value = try JSONDecoder().decode(ProcessingMetadata.self, from: Data(#"{"version":1,"source_duration_seconds":12,"edit":{"start_us":0,"end_us":null,"speed_num":1,"speed_den":1,"tidy":false,"interpolate_fps":null}}"#.utf8))
    #expect(value.isValid && value.summary == nil)
}
