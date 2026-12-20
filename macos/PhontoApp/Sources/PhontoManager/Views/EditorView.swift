import AppKit
import SwiftUI
import PhontoCore

/// End the sheet's own editing session before SwiftUI disables any text field.
/// Disabling an active NSTextField can abort input inside a view update and
/// reenter AttributeGraph. A global key window may belong to another sheet.
@MainActor final class DraftTextInput {
    weak var anchor: NSView?
    private var resigning = false

    /// The download can finish after another draft starts trimming or opens
    /// Compare Output. Keep the draft writable until that editor returns.
    func finishBeforeModelRefresh(nativeTrimDraftID: UUID?) -> Bool {
        guard nativeTrimDraftID == nil, let window = anchor?.window, window.attachedSheet == nil else {
            return false
        }
        return finish()
    }

    func finish() -> Bool {
        guard !resigning, let window = anchor?.window else { return false }
        guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor else { return true }
        // A composing input method still owns the candidate. Let it finish
        // first rather than importing the last committed (possibly old) name.
        guard !editor.hasMarkedText() else { return false }
        resigning = true
        defer { resigning = false }
        return window.makeFirstResponder(nil) && window.firstResponder !== editor
    }

    struct Anchor: NSViewRepresentable {
        let input: DraftTextInput
        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            input.anchor = view
            return view
        }
        func updateNSView(_ view: NSView, context: Context) {}
    }
}

struct EditorView: View {
    @Bindable var store: AppStore
    @State private var selectedID: UUID?
    @State private var nativeTrimDraftID: UUID?
    @State private var textInput = DraftTextInput()
    private var valid: Bool {
        !store.drafts.isEmpty && store.drafts.allSatisfy {
            $0.supportsProcessing && $0.edit.isValid(duration: $0.duration) && !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.text("ui.editor.title")).font(.title2).fontWeight(.semibold)
                    Text(L10n.text(store.drafts.first?.priorWallpaperID == nil ? "ui.editor.description" : "reprocess.workflow"))
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Text(L10n.plural("ui.editor.count", store.drafts.count)).foregroundStyle(.secondary)
            }.padding(20)
            if let failure = store.failure {
                ErrorBanner(error: failure, isExpanded: $store.failureDetailsExpanded, dismiss: { store.dismissFailure() })
            }
            if !store.catalogCompatibility.permitsActivation {
                Label(store.catalogCompatibility.userMessage, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.bottom, 12)
            }
            Divider()
            HSplitView {
                List(selection: $selectedID) {
                    ForEach(store.drafts) { draft in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(draft.url.deletingPathExtension().lastPathComponent).lineLimit(2)
                            Text(L10n.format("ui.editor.duration", draft.duration)).font(.caption).foregroundStyle(.secondary)
                        }.padding(.vertical, 4).tag(draft.id)
                    }
                }.listStyle(.sidebar).frame(minWidth: 190, idealWidth: 210, maxWidth: 270)
                    .accessibilityLabel(L10n.text("ui.editor.videos_accessibility"))
                    .disabled(nativeTrimDraftID != nil || store.isPreparing)
                if let id = selectedID, let index = store.drafts.firstIndex(where: { $0.id == id }) {
                    DraftEditor(store: store, draft: draftBinding(id: id, fallback: store.drafts[index]), draftID: id,
                                nativeTrimDraftID: $nativeTrimDraftID,
                                canEditDraft: { store.canEditDraft(id: id) && selectedID == id },
                                finishEditing: textInput.finish,
                                mayBeginTrim: { store.canEditDraft(id: id) && selectedID == id && nativeTrimDraftID == nil },
                                downloading: store.downloadingModel,
                                requestModel: {
                                    store.requestSuperResolutionModel(for: id) {
                                        textInput.finishBeforeModelRefresh(nativeTrimDraftID: nativeTrimDraftID)
                                    }
                                },
                                analyzing: store.analyzingDraftID == id && store.analysisKind == .frames,
                                analysisFraction: store.analyzingDraftID == id ? store.analysisFraction : nil,
                                analyzeFrames: { store.analyzeFrames(draftID: id) },
                                canAnalyzeFrames: store.canAnalyzeDraft(id: id),
                                loopAnalyzing: store.analyzingDraftID == id && store.analysisKind == .loop,
                                canAnalyzeLoop: store.canAnalyzeLoop(id: id),
                                analysisFinishing: store.isAnalysisFinishing,
                                analyzeLoop: { store.analyzeLoop(draftID: id) },
                                cancelAnalysis: { store.cancelAnalysis() },
                                applyLoopCandidate: { store.applyLoopCandidate($0, draftID: id) })
                        .id(id).disabled(store.isPreparing)
                } else {
                    ContentUnavailableView(L10n.text("ui.editor.select_video"), systemImage: "film")
                }
            }
            Divider()
            HStack {
                if nativeTrimDraftID != nil {
                    Text(L10n.text("ui.editor.finish_trim"))
                        .font(.caption).foregroundStyle(.secondary)
                } else if store.isAnalysisFinishing {
                    ProgressView().controlSize(.small)
                    Text(L10n.text("ui.analysis.finishing")).font(.callout).foregroundStyle(.secondary)
                } else if store.isPreparing {
                    ProgressView().controlSize(.small)
                    Text(store.preparationText).font(.callout).foregroundStyle(.secondary)
                } else {
                    Text(L10n.text("ui.editor.confirm_description"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L10n.text("ui.common.cancel")) { store.cancelAnalysis(); store.editorPresented = false; store.drafts = [] }
                    .keyboardShortcut(.cancelAction).disabled(store.isPreparing || nativeTrimDraftID != nil)
                Button(L10n.text("ui.editor.enqueue")) {
                    guard textInput.finish() else { return }
                    store.confirmDrafts()
                }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(!valid || !store.catalogCompatibility.permitsActivation || store.isPreparing || store.quitPending || nativeTrimDraftID != nil || store.isAnalysisBusy)
                    .accessibilityLabel(L10n.text("ui.editor.enqueue_accessibility"))
            }.padding(.horizontal, 20).padding(.vertical, 16)
        }
        .frame(minWidth: 960, idealWidth: 1030, minHeight: 730, idealHeight: 810)
        .background(DraftTextInput.Anchor(input: textInput).allowsHitTesting(false))
        .interactiveDismissDisabled(store.isPreparing || nativeTrimDraftID != nil)
        .onAppear { selectedID = store.drafts.first?.id }
        .onChange(of: selectedID) {
            if let analyzing = store.analyzingDraftID, analyzing != selectedID { store.cancelAnalysis() }
        }
        .onDisappear { store.cancelAnalysis() }
    }

    /// Sheet dismissal clears the array before SwiftUI necessarily dismantles all
    /// children. A stale player callback must not dereference an old array index.
    private func draftBinding(id: UUID, fallback: VideoDraft) -> Binding<VideoDraft> {
        Binding(get: { store.drafts.first(where: { $0.id == id }) ?? fallback },
                set: { value in
                    guard value.id == id, store.canEditDraft(id: id) else { return }
                    store.updateDraft(value)
                })
    }
}

private struct DraftEditor: View {
    let store: AppStore
    @State private var comparisonStart: Double?
    @Binding var draft: VideoDraft
    let draftID: UUID
    @Binding var nativeTrimDraftID: UUID?
    let canEditDraft: () -> Bool
    let finishEditing: () -> Bool
    let mayBeginTrim: () -> Bool
    let downloading: Bool
    let requestModel: () -> Void
    let analyzing: Bool
    let analysisFraction: Double?
    let analyzeFrames: () -> Void
    let canAnalyzeFrames: Bool
    let loopAnalyzing: Bool
    let canAnalyzeLoop: Bool
    let analysisFinishing: Bool
    let analyzeLoop: () -> Void
    let cancelAnalysis: () -> Void
    let applyLoopCandidate: (LoopCandidate) -> Void
    @State private var preview = PreviewController()
    @State private var trimRequestID = 0
    @State private var preparingNativeTrim = false
    @State private var preciseTimeExpanded = false
    private var isValid: Bool { draft.edit.isValid(duration: draft.duration) }
    private var isTrimming: Bool { nativeTrimDraftID == draftID }
    // Do not let a field regain focus while AVKit becomes ready to trim.
    private var textFieldsLocked: Bool { preparingNativeTrim || isTrimming }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                RatioPreviewFrame(videoSize: preview.presentationSize ?? CGSize(width: draft.width, height: draft.height),
                                  nativeControls: isTrimming || preparingNativeTrim) {
                    NativeTrimPlayerView(controller: preview, draft: draft, requestID: trimRequestID,
                                     mayBegin: mayBeginTrim,
                                     activityChanged: { active in
                                         if active { nativeTrimDraftID = draftID }
                                         else if nativeTrimDraftID == draftID { nativeTrimDraftID = nil }
                                     },
                                     readinessChanged: { preparingNativeTrim = $0 },
                                     reviewed: { edit, message in
                                         if let edit { draft.edit = edit }
                                         draft.nativeTrimMessage = message
                                     })
                }
                HStack {
                    if preparingNativeTrim {
                        ProgressView().controlSize(.mini)
                        Text(L10n.text("ui.editor.preparing_trim")).font(.caption).foregroundStyle(.secondary)
                    } else {
                        Label(L10n.text("ui.editor.output_muted"), systemImage: "speaker.slash").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(L10n.text("ui.editor.trim")) {
                        guard !preparingNativeTrim, finishEditing(), mayBeginTrim(), isValid else { return }
                        preparingNativeTrim = true
                        trimRequestID += 1
                    }
                        .disabled(isTrimming || preparingNativeTrim || !isValid || preview.timelineFailure != nil)
                        .accessibilityLabel(L10n.text("ui.editor.trim"))
                        .help(L10n.text("ui.editor.trim_help"))
                    if draft.width > 0 {
                        Text(draft.mediaSummary).font(.caption).foregroundStyle(.secondary)
                            .help(L10n.text("ui.editor.media_help"))
                    }
                }
                if let message = draft.nativeTrimMessage, preview.timelineFailure == nil {
                    Text(message).font(.caption).foregroundStyle(.orange)
                }
                if let message = preview.timelineFailure {
                    Text(message).font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.text("ui.editor.display_name")).font(.headline)
                    TextField(L10n.text("ui.editor.name_placeholder"), text: Binding(get: { draft.displayName }, set: { name in
                        guard name != draft.name else { return }
                        var updated = draft
                        updated.name = name
                        updated.nameWasEdited = true
                        draft = updated
                    }))
                        .textFieldStyle(.roundedBorder).accessibilityLabel(L10n.text("ui.editor.name_accessibility"))
                    if draft.nameWasEdited {
                        Button(L10n.text("ui.editor.restore_filename")) {
                            draft.name = draft.url.deletingPathExtension().lastPathComponent
                            draft.nameWasEdited = false
                        }.buttonStyle(.link).font(.caption)
                    }
                }.disabled(textFieldsLocked)
                DisclosureGroup(isExpanded: preciseTimeExpansion) {
                    HStack {
                        timeInput(title: L10n.text("ui.editor.start"), value: $draft.edit.start, label: L10n.text("ui.editor.start_accessibility"))
                        Spacer()
                        timeInput(title: L10n.text("ui.editor.end"), value: $draft.edit.end, label: L10n.text("ui.editor.end_accessibility"))
                    }.padding(.top, 6)
                    if !isValid { Text(L10n.text("ui.editor.invalid_range")).font(.caption).foregroundStyle(.red) }
                } label: {
                    Text(L10n.text("ui.editor.precise_time")).font(.headline)
                }.disabled(textFieldsLocked)
                FrameProcessingSection(interpolateFps: $draft.processing.interpolateFps,
                                       analysis: draft.frameAnalysis, message: draft.frameAnalysisMessage,
                                       analyzing: analyzing, fraction: analysisFraction,
                                       canAnalyze: canAnalyzeFrames && !isTrimming,
                                       analyze: analyzeFrames, cancel: cancelAnalysis)
                    .disabled(isTrimming)
                VideoOutputSection(draft: $draft, downloading: downloading, requestModel: requestModel)
                    .disabled(isTrimming)
                HStack {
                    Button {
                        preview.player?.pause()
                        let current = (preview.player?.currentTime().seconds ?? draft.edit.start) - preview.timelineOffset
                        comparisonStart = current.isFinite ? max(current, draft.edit.start) : draft.edit.start
                    } label: {
                        Label(L10n.text("compare.title"), systemImage: "rectangle.split.2x1")
                    }
                    .disabled(isTrimming || preparingNativeTrim || !isValid || !draft.supportsProcessing ||
                              !canAnalyzeFrames || store.operationActive || draft.sourceToken == nil)
                    Text(L10n.text("compare.explain")).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 10)
                    ProcessingPresetMenu(store: store, draft: draft)
                        .disabled(isTrimming || preparingNativeTrim || !canAnalyzeFrames || !draft.supportsProcessing)
                }
                LoopAnalysisSection(draft: draft, analyzing: loopAnalyzing, fraction: analysisFraction,
                                    canAnalyze: canAnalyzeLoop && !isTrimming, finishing: analysisFinishing,
                                    analyze: analyzeLoop, cancel: cancelAnalysis, apply: applyLoopCandidate)
                    .disabled(isTrimming)
                HStack {
                    if isValid {
                        Text(L10n.format("ui.editor.range", draft.edit.rangeSummary))
                            .font(.callout).monospacedDigit()
                            .help(L10n.text("ui.editor.range_help"))
                    }
                    Text(L10n.format("ui.editor.speed", draft.edit.speed))
                        .font(.callout).monospacedDigit()
                    Text(isValid ? L10n.format("ui.editor.estimated_duration", draft.edit.outputDuration) : L10n.text("ui.editor.invalid_selection"))
                        .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    Button(L10n.text("ui.editor.reset")) { draft.edit = ClipEdit(end: draft.duration) }
                        .accessibilityLabel(L10n.text("ui.editor.reset"))
                }.disabled(isTrimming)
            }.padding(.horizontal, 20).padding(.vertical, 16)
        }
        .sheet(isPresented: Binding(get: { comparisonStart != nil }, set: { if !$0 { comparisonStart = nil } })) {
            ComparisonView(store: store, original: draft, start: comparisonStart ?? draft.edit.start) { value in
                guard canEditDraft(), !isTrimming else { return }
                draft.processing = value
            }
        }
        .onAppear {
            // Native menu selection updates the output parameter synchronously,
            // before a following Confirm action can snapshot the draft.
            preview.onPlaybackSpeedChanged = { speed in
                guard canEditDraft(), !isTrimming, !preview.isNativeTrimming,
                      speed.isFinite, speed > 0, (0.25...2).contains(speed), draft.edit.speed != speed else { return }
                draft.edit.speed = speed
            }
            preview.load(draft.url, edit: draft.edit, trackStart: draft.trackStart, duration: draft.duration)
        }
        .onChange(of: draft.edit) { _, newValue in if newValue.isValid(duration: draft.duration) { preview.update(newValue) } }
        .onDisappear {
            preview.onPlaybackSpeedChanged = nil
            preview.stop()
            if nativeTrimDraftID == draftID { nativeTrimDraftID = nil }
        }
    }
    private var preciseTimeExpansion: Binding<Bool> {
        Binding(get: { preciseTimeExpanded || !isValid }, set: { preciseTimeExpanded = $0 })
    }
    private func timeInput(title: String, value: Binding<Double>, label: String) -> some View {
        HStack(spacing: 6) {
            Text(title).foregroundStyle(.secondary)
            TextField(title, value: value, format: .number.precision(.fractionLength(0...3)))
                .frame(width: 90).textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).accessibilityLabel(label)
            Text(L10n.text("ui.editor.seconds_unit")).foregroundStyle(.secondary)
        }
    }
}
