import AppKit
import SwiftUI
import Testing
import PhontoCore
@testable import PhontoManager

private actor EditorProbe: WallpaperBackend {
    private(set) var requests: [String] = []
    let token = UUID().uuidString

    func performRequest(_ arguments: [String], expectedCommand: String,
                        progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        requests.append(expectedCommand)
        guard expectedCommand == "probe" else {
            throw BackendFailure(code: "unexpected_request", message: "Only a synthetic probe is allowed.")
        }
        return try BackendEvent.decode(JSONSerialization.data(withJSONObject: [
            "version": 1, "type": "result", "command": "probe", "input_path": arguments.last ?? "",
            "duration_seconds": 4, "track_start_seconds": 0, "display_width": 32, "display_height": 32,
            "source_id": "synthetic", "source_token": token, "variant_id": UUID().uuidString, "exists": false
        ]))
    }
}

@Test(.timeLimit(.minutes(1)), arguments: ["focused", "defocused", "latin", "composing"])
@MainActor func editorConfirmationPreservesName(input: String) async throws {
    LayoutTestSupport.prepareApplication()
    let movie = try #require(Bundle.module.url(forResource: "solid-4s", withExtension: "mp4"))
    let backend = EditorProbe()
    let draft = VideoDraft(url: movie, duration: 4, width: 32, height: 32, sourceToken: backend.token)
    let suite = "PhontoTests.EditorConfirmation." + UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let store = catalogReadyFixture(AppStore(client: backend, preferences: preferences,
        locationProbeStatus: { .notRegistered }, automationStatus: { .notRegistered }))
    store.drafts = [draft]; store.editorPresented = true; store.queue.paused = true
    let (host, window) = LayoutTestSupport.mount(EditorView(store: store), size: CGSize(width: 1030, height: 810))
    defer { LayoutTestSupport.unmount(window) }
    for _ in 0..<4 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }

    func nameField(_ view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable, field.stringValue == draft.name { return field }
        for child in view.subviews {
            if let field = nameField(child) { return field }
        }
        return nil
    }
    // Route the real default button in the mounted editor without relying on
    // a particular button hierarchy, a visible window or global key events.
    func pressEnqueue() throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        #expect(host.performKeyEquivalent(with: event))
    }

    let field = try #require(nameField(host))
    try #require(window.makeFirstResponder(field))
    let editor = try #require(field.currentEditor() as? NSTextView)
    editor.selectAll(nil)
    if input == "composing" {
        editor.setMarkedText("wanxia", selectedRange: NSRange(location: 6, length: 0), replacementRange: editor.selectedRange())
        try #require(editor.hasMarkedText())
        try pressEnqueue()
        try #require(window.firstResponder === editor && editor.hasMarkedText())
        try #require(!store.isPreparing && store.queue.jobs.isEmpty)
    }
    let name = input == "latin" ? "Sunset" : "晚霞"
    editor.insertText(name, replacementRange: editor.hasMarkedText() ? editor.markedRange() : editor.selectedRange())
    try #require(window.firstResponder === editor && !editor.hasMarkedText())
    if input == "defocused" { try #require(window.makeFirstResponder(nil)) }

    try pressEnqueue()
    #expect(window.firstResponder !== editor && field.currentEditor() == nil)
    try #require(store.isPreparing)
    // A repeat activation before SwiftUI redraws must not start another probe.
    #expect(store.confirmDrafts() == nil)
    for _ in 0..<100 {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(20))
        if !store.isPreparing { break }
    }
    #expect(!store.isPreparing && !store.editorPresented && store.page == .queue)
    #expect(store.queue.jobs.map { $0.draft.name } == [name])
    let checkpoint = try QueueCheckpoint.load(from: preferences)
    #expect(checkpoint.map { $0.draft.name } == [name])
    #expect(await backend.requests == ["probe"])
}

@Test @MainActor func editorConfirmationModelRefreshRespectsPendingTextInput() async throws {
    let backend = EditorProbe()
    let draft = VideoDraft(url: URL(fileURLWithPath: "/synthetic/model.mov"), duration: 4,
                           width: 1280, height: 720, encodedWidth: 1280, encodedHeight: 720,
                           sourceToken: backend.token, resolutionSupport: .init(model: .downloading))
    let store = catalogReadyFixture(AppStore(client: backend, locationProbeStatus: { .notRegistered },
                                            automationStatus: { .notRegistered }))
    store.drafts = [draft]; store.editorPresented = true
    var attempts = 0
    let refresh = try #require(store.requestSuperResolutionModel(for: draft.id) {
        attempts += 1
        #expect(!store.isPreparing)
        return false
    })
    await refresh.value
    #expect(attempts == 1 && !store.isPreparing && !store.downloadingModel)
    #expect(store.editorPresented && store.queue.jobs.isEmpty)
    #expect(await backend.requests.isEmpty)
}

@MainActor private final class EditorHostWindow: NSWindow {
    var comparison: NSWindow?
    override var attachedSheet: NSWindow? { comparison ?? super.attachedSheet }
}

@Test @MainActor func editorConfirmationModelRefreshWaitsForDraftEditors() async throws {
    LayoutTestSupport.prepareApplication()
    let backend = EditorProbe()
    let draft = VideoDraft(url: URL(fileURLWithPath: "/synthetic/model.mov"), duration: 4,
                           width: 32, height: 32, encodedWidth: 32, encodedHeight: 32,
                           sourceToken: backend.token, resolutionSupport: .init(model: .downloading))
    let store = catalogReadyFixture(AppStore(client: backend, locationProbeStatus: { .notRegistered },
                                            automationStatus: { .notRegistered }))
    store.drafts = [draft]; store.editorPresented = true
    let input = DraftTextInput()
    let window = EditorHostWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                                  styleMask: [.titled], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    input.anchor = window.contentView

    // A model status check takes the same post-download path without any network access.
    // Enter each editor after requesting the check, before its main-actor task can run.
    var trimming: UUID?
    func checkModel() throws -> Task<Void, Never> {
        try #require(store.requestSuperResolutionModel(for: draft.id) {
            input.finishBeforeModelRefresh(nativeTrimDraftID: trimming)
        })
    }

    let first = try checkModel()
    trimming = UUID()  // Another draft can own the trim session in this same sheet.
    await first.value
    #expect(await backend.requests.isEmpty)
    #expect(!store.isPreparing && !store.downloadingModel && store.canEditDraft(id: draft.id))
    trimming = nil

    let second = try checkModel()
    window.comparison = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
    await second.value
    #expect(await backend.requests.isEmpty)
    #expect(!store.isPreparing && !store.downloadingModel && store.canEditDraft(id: draft.id))
    window.comparison = nil

    try await checkModel().value
    #expect(await backend.requests == ["probe"])
    #expect(store.failure == nil && store.queue.jobs.isEmpty)
}
