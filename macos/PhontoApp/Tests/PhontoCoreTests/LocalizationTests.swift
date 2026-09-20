import Foundation
import Testing
@testable import PhontoCore

@Test func onlyTheFirstPreferredLanguageSelectsSimplifiedChinese() {
    for value in ["zh", "zh-Hans", "zh-Hans-CN", "zh-CN", "zh-SG", "zh-MY"] {
        #expect(AppLanguage.resolve(preferredLanguages: [value, "en-US"]) == .simplifiedChinese)
    }
    for value in ["", "zh-Hant", "zh-TW", "zh-HK", "zh-MO", "en", "en-US", "en-GB", "ja", "fr-FR", "ar", "invalid"] {
        #expect(AppLanguage.resolve(preferredLanguages: [value, "zh-Hans"]) == .english)
    }
    #expect(AppLanguage.resolve(preferredLanguages: []) == .english)
}

@Test func bothLanguagesResolveTheSameTemplatesAndPluralCounts() {
    #expect(L10n.text("app.cancel", language: .english) == "Cancel")
    #expect(L10n.text("app.cancel", language: .simplifiedChinese) == "取消")
    #expect(L10n.plural("ui.editor.count", 0, language: .english) == "0 videos")
    #expect(L10n.plural("ui.editor.count", 1, language: .english) == "1 video")
    #expect(L10n.plural("ui.editor.count", 2, language: .english) == "2 videos")
    #expect(L10n.plural("ui.editor.count", 1, language: .simplifiedChinese) == "1 个视频")
    #expect(L10n.format("processing.clip", 1.25, 5.0, language: .english) == "Clip 1.25–5.00 s")
    #expect(L10n.format("processing.clip", 1.25, 5.0, language: .simplifiedChinese) == "片段 1.25–5.00 秒")
}

@Test func startupLanguageOnlyChangesTheVolatileArgumentDomain() throws {
    let suite = "phonto-language-test-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let before = defaults.persistentDomain(forName: suite) as NSDictionary?
    defaults.setVolatileDomain(["AppleLanguages": ["ja", "zh-Hans"], "UnrelatedArgument": "retained"], forName: UserDefaults.argumentDomain)
    #expect(AppLanguage.bootstrap(defaults: defaults) == .english)
    let arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    #expect(arguments["AppleLanguages"] as? [String] == ["en-US"])
    #expect(arguments["UnrelatedArgument"] as? String == "retained")
    #expect(defaults.persistentDomain(forName: suite) as NSDictionary? == before)
}

@Test func keyedBackendDetailsPreserveArgumentsAndLegacyFallbacks() throws {
    let failure = BackendFailure(code: "encoding_failed", message: "technical", detail: "English fallback",
        detailKey: "backend.detail.interpolation_dimensions", detailArguments: ["width": "3840", "height": "2160"])
    #expect(failure.localizedDetail(language: .english) == "The system frame interpolation processor does not support 3840×2160 frames.")
    #expect(failure.localizedDetail(language: .simplifiedChinese) == "系统插帧处理器不支持 3840×2160 的画面尺寸。")
    #expect(L10n.detail(key: "backend.detail.future", arguments: nil, fallback: "future fallback", language: .simplifiedChinese) == "future fallback")
    #expect(L10n.detail(key: nil, arguments: nil, fallback: "旧版原始原因", language: .english) == "旧版原始原因")
    #expect(L10n.detail(key: failure.detailKey, arguments: ["width": "1"], fallback: "missing argument") == "missing argument")
    #expect(L10n.detail(key: "app.cancel", arguments: nil, fallback: "unrelated key") == "unrelated key")
    #expect(L10n.detail(key: failure.detailKey, arguments: ["width": "{height}", "height": "2"], fallback: nil, language: .english)?.contains("{height}×2") == true)
    for code in ["not_found", "internal_error", "backend_unavailable", "future_code"] {
        #expect(BackendFailure(code: code, message: "raw technical content").userMessage != "raw technical content")
    }
}

@Test func helperCarriesLocalizedDetailThroughTheTerminalBarrier() async throws {
    let script = #"""
    #!/bin/sh
    printf '%s\n' '{"version":1,"type":"error","code":"encoding_failed","message":"technical","detail":"fallback","detail_key":"backend.detail.interpolation_dimensions","detail_arguments":{"width":"3840","height":"2160"}}'
    exit 1
    """#
    try await withHelper(script) { client in
        do {
            _ = try await client.run(["list-lockscreen-wallpapers", "--json"], expectedCommand: "list")
            Issue.record("Expected the helper to fail")
        } catch let failure as BackendFailure {
            #expect(failure.detailKey == "backend.detail.interpolation_dimensions")
            #expect(failure.detailArguments == ["width": "3840", "height": "2160"])
            #expect(failure.localizedDetail(language: .simplifiedChinese)?.contains("3840×2160") == true)
            var queue = ImportQueue()
            queue.append(ImportJob(draft: VideoDraft(url: URL(fileURLWithPath: "/tmp/名称.mov"), duration: 4, width: 32, height: 32), variantID: "fixture"))
            let started = queue.beginNext()
            let job = try #require(started)
            queue.finish(id: job.id, failure: failure)
            #expect(queue.jobs[0].failureDetail == failure.localizedDetail)
            #expect(queue.jobs[0].draft.name == "名称")
        }
    }
}

@Test func malformedLocalizationFieldsFailDecoding() throws {
    let cases: [[String: Any]] = [
        ["detail_key": ""], ["detail_key": "backend.detail.test", "detail": ""],
        ["detail_arguments": ["width": "1"]], ["detail_key": "key", "detail_arguments": ["": "1"]],
        ["detail_key": "key", "detail_arguments": ["width": 1]],
        ["detail_key": "   "], ["detail_key": "key", "detail": " \n"],
        ["detail_key": "key", "detail_arguments": [" ": "1"]],
        ["type": "progress", "detail_key": "key"], ["type": "result", "detail_key": "key"],
        ["detail_key": NSNull()], ["detail_key": "key", "detail_arguments": NSNull()]
    ]
    for extra in cases {
        var object: [String: Any] = ["version": 1, "type": "error", "code": "encoding_failed", "message": "tech", "detail": "fallback"]
        object.merge(extra) { _, new in new }
        let data = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: (any Error).self) { try BackendEvent.decode(data) }
    }
}
