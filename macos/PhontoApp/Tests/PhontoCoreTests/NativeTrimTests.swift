import Foundation
import Testing
@testable import PhontoCore

@Test func nativeTrimConvertsTrackCoordinatesAndPreservesSpeed() {
    var state = NativeTrimSession()
    let id = UUID()
    let original = ClipEdit(start: 0, end: 6, speed: 0.5)
    let token = state.begin(draftID: id, edit: original, duration: 6, trackStart: 2)!
    let result = state.finish(token: token, draftID: id, decision: .confirm(absoluteStart: 3.25, absoluteEnd: 6.75))
    #expect(result == .accepted(ClipEdit(start: 1.25, end: 4.75, speed: 0.5)))
    #expect(!state.isActive)
}

@Test func cancellingNativeTrimRestoresExactPreviousSelection() {
    var state = NativeTrimSession()
    let id = UUID()
    let original = ClipEdit(start: 1.23456789, end: 8.7654321, speed: 1.5)
    let token = state.begin(draftID: id, edit: original, duration: 10, trackStart: 3)!
    #expect(state.finish(token: token, draftID: id, decision: .cancel) == .accepted(original))
}

@Test func noOpNativeTrimKeepsExactFullRangeAndDefaultImportIdentity() {
    var draft = VideoDraft(url: URL(fileURLWithPath: "/tmp/Chinese 原片.mov"), duration: 10.927583333333333, width: 1920, height: 1080)
    let originalArguments = BackendArguments.install(draft)
    var state = NativeTrimSession()
    let token = state.begin(draftID: draft.id, edit: draft.edit, duration: draft.duration, trackStart: 0)!
    let result = state.finish(token: token, draftID: draft.id, decision: .confirm(absoluteStart: 0, absoluteEnd: 10.927583))
    guard case .accepted(let edit) = result else { Issue.record("No-op trim rejected"); return }
    draft.edit = edit
    #expect(draft.isUnedited)
    #expect(edit.end == 10.927583333333333)
    #expect(BackendArguments.install(draft) == originalArguments)
    #expect(!BackendArguments.install(draft).contains("--end"))
}

@Test func staleNativeCallbacksCannotConsumeAnotherDraftSession() {
    var state = NativeTrimSession()
    let first = UUID(), second = UUID()
    let edit = ClipEdit(end: 5)
    let oldToken = state.begin(draftID: first, edit: edit, duration: 5, trackStart: 0)!
    #expect(state.begin(draftID: second, edit: edit, duration: 5, trackStart: 0) == nil)
    state.invalidate()
    let newToken = state.begin(draftID: second, edit: edit, duration: 5, trackStart: 0)!
    #expect(state.finish(token: oldToken, draftID: first, decision: .cancel) == .ignored)
    #expect(state.isActive)
    #expect(state.finish(token: newToken, draftID: first, decision: .cancel) == .ignored)
    #expect(state.finish(token: newToken, draftID: second, decision: .cancel) == .accepted(edit))
}

@Test func nativeTrimRejectsAudioTailAndOutOfTrackBounds() {
    let original = ClipEdit(end: 10.927583333333333)
    for bounds: (Double?, Double?) in [(2, 13.0), (0, 8), (5, 4), (.nan, 8)] {
        var state = NativeTrimSession()
        let id = UUID()
        let token = state.begin(draftID: id, edit: original, duration: original.end, trackStart: 2)!
        #expect(state.finish(token: token, draftID: id, decision: .confirm(absoluteStart: bounds.0, absoluteEnd: bounds.1)) == .invalid(previous: original))
    }
}

@Test func invalidAVKitTimeMeansNaturalVideoRangeNotAudioDuration() {
    var state = NativeTrimSession()
    let id = UUID()
    let original = ClipEdit(end: 6.006666666666667)
    let token = state.begin(draftID: id, edit: original, duration: original.end, trackStart: 2)!
    #expect(state.finish(token: token, draftID: id, decision: .confirm(absoluteStart: nil, absoluteEnd: nil)) == .accepted(original))
}
