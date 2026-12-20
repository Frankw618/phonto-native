import SwiftUI
import PhontoCore
import AVFoundation

struct ComparisonView: View {
    @Environment(\.dismiss) private var dismiss
    let store: AppStore
    let apply: (VideoProcessingOptions) -> Void
    @State private var draft: VideoDraft
    @State private var start: Double
    @State private var seconds = 3.0
    @State private var playback = ComparisonPlayback()
    @State private var canvasMode = false
    @State private var split: CGFloat = 0.5
    @State private var zoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var initialPan: CGSize?
    @State private var failure: String?

    init(store: AppStore, original: VideoDraft, start: Double, apply: @escaping (VideoProcessingOptions) -> Void) {
        self.store = store; self.apply = apply
        _draft = State(initialValue: original)
        _start = State(initialValue: max(original.edit.start, min(start, original.edit.end - 3 * original.edit.speed)))
    }
    private var limit: Double { max(draft.edit.start, draft.edit.end - seconds * draft.edit.speed) }
    private var request: ComparisonRequest? { ComparisonRequest(draft: draft, start: start, seconds: seconds) }
    private var rendering: Bool { store.analysisKind == .comparison }
    private var busy: Bool { store.isAnalysisBusy || playback.loading }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text(L10n.text("compare.title")).font(.title2.weight(.semibold))
                Spacer()
                if playback.previous != nil {
                    Picker(L10n.text("compare.left"), selection: Binding(get: { playback.comparingRenders },
                        set: { playback.usePrevious($0) })) {
                        Text(L10n.text("compare.original")).tag(false)
                        Text(L10n.text("compare.previous")).tag(true)
                    }.fixedSize().disabled(busy)
                }
                Picker(L10n.text("compare.mode"), selection: $canvasMode) {
                    Text(L10n.text("compare.wipe")).tag(false)
                    Text(L10n.text("compare.side")).tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                Picker(L10n.text("compare.zoom"), selection: $zoom) {
                    ForEach([CGFloat(1), 2, 4], id: \.self) { level in
                        Text(verbatim: "\(Int(level))×").tag(level)
                    }
                }.fixedSize().onChange(of: zoom) { pan = .zero; initialPan = nil }
            }
            surface
            transport.disabled(playback.sample == nil || busy)
            Divider()
            options.disabled(busy)
            if let reason = failure ?? playback.error {
                Text(reason).foregroundStyle(.orange).font(.callout).lineLimit(3).help(reason)
            }
            footer
        }
        .padding(20)
        .frame(minWidth: 856, idealWidth: 960, minHeight: 580, idealHeight: 670)
        .interactiveDismissDisabled(busy)
        .onAppear { if playback.sample == nil { render() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            playback.close()
        }
        .onDisappear {
            if rendering { store.cancelAnalysis() }
            playback.close()
        }
    }

    private var surface: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black
                if playback.sample != nil {
                    ComparisonCanvas(playback: playback, divider: split, sideBySide: canvasMode, zoom: zoom, pan: pan)
                        .allowsHitTesting(false)
                    Color.clear.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 2)
                        .onChanged { v in
                            guard zoom > 1 else { return }
                            let origin = initialPan ?? pan
                            initialPan = origin
                            let width = proxy.size.width / (canvasMode ? 2 : 1)
                            pan.width = min(0.5, max(-0.5, origin.width - v.translation.width / max(1, width * (zoom - 1))))
                            pan.height = min(0.5, max(-0.5, origin.height - v.translation.height / max(1, proxy.size.height * (zoom - 1))))
                        }.onEnded { _ in initialPan = nil })
                    if !canvasMode {
                        ZStack {
                            Rectangle().fill(.white).frame(width: 1.5)
                            Image(systemName: "arrow.left.and.right").font(.caption.bold()).foregroundStyle(.black)
                                .padding(7).background(.white, in: Circle())
                        }
                        .frame(width: 32, height: proxy.size.height).contentShape(Rectangle())
                        .position(x: proxy.size.width * split, y: proxy.size.height / 2)
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("comparison"))
                            .onChanged { split = min(0.98, max(0.02, $0.location.x / max(1, proxy.size.width))) })
                        .accessibilityLabel(L10n.text("compare.wipe"))
                        .accessibilityAdjustableAction { direction in
                            split = min(0.98, max(0.02, split + (direction == .increment ? 0.05 : -0.05)))
                        }
                    }
                    VStack {
                        HStack {
                            badge(playback.comparingRenders ? playback.previous : nil)
                            Spacer(minLength: 16)
                            badge(playback.sample)
                        }
                        Spacer()
                    }.padding(10).allowsHitTesting(false)
                }
                if busy {
                    VStack(spacing: 10) {
                        if let fraction = store.analysisFraction {
                            ProgressView(value: fraction).frame(width: 220)
                        } else { ProgressView().controlSize(.small) }
                        Text(L10n.text("compare.working")).font(.callout)
                    }.padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                } else if playback.sample == nil {
                    Text(L10n.text("compare.empty")).foregroundStyle(.white)
                }
            }.coordinateSpace(name: "comparison")
        }.frame(minHeight: 245).clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func badge(_ sample: ComparisonSample?) -> some View {
        let label: String
        if let sample {
            let options = sample.request.options
            let rate = options.interpolateFps.map { " · \($0) fps" } ?? ""
            let scale = options.superResolution == .off ? "" : " · \(options.superResolution.title)"
            label = "\(sample.plan.displayWidth) × \(sample.plan.displayHeight)\(scale)\(rate) · \(options.quality.title) · \(sample.plan.bitrate / 1_000_000) Mbps"
        } else { label = L10n.text("compare.original") }
        return Text(label).font(.caption.weight(.medium)).lineLimit(2).foregroundStyle(.white)
            .padding(.horizontal, 9).padding(.vertical, 5).background(.black.opacity(0.64), in: RoundedRectangle(cornerRadius: 6))
    }

    private var transport: some View {
        HStack(spacing: 13) {
            Button { playback.step(false) } label: { Image(systemName: "backward.frame.fill") }
                .accessibilityLabel(L10n.text("compare.back"))
            Button { playback.togglePlayback() } label: { Image(systemName: playback.playing ? "pause.fill" : "play.fill") }
                .accessibilityLabel(L10n.text(playback.playing ? "compare.pause" : "compare.play"))
            Button { playback.step(true) } label: { Image(systemName: "forward.frame.fill") }
                .accessibilityLabel(L10n.text("compare.forward"))
            Slider(value: Binding(get: { playback.position }, set: { playback.seek($0) }),
                   in: 0...max(0.001, playback.sample?.duration ?? 1))
                .accessibilityLabel(L10n.text("compare.scrub"))
            Text(verbatim: String(format: "%.3f / %.3f s", playback.position, playback.sample?.duration ?? 0))
                .font(.callout.monospacedDigit()).frame(minWidth: 118, alignment: .trailing)
        }.buttonStyle(.borderless)
    }

    private var processing: Binding<VideoProcessingOptions> {
        Binding(get: { draft.processing }, set: { options in
            var updated = draft
            updated.processing = options
            updated.adjustQualityForOutput()
            draft = updated
        })
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.text("compare.start"))
                TextField(L10n.text("compare.start"), value: $start, format: .number.precision(.fractionLength(0...3)))
                    .labelsHidden().frame(width: 80).textFieldStyle(.roundedBorder)
                    .onChange(of: start) { start = min(limit, max(draft.edit.start, start)) }
                Slider(value: $start, in: draft.edit.start...max(draft.edit.start + 0.000001, limit))
                    .disabled(limit <= draft.edit.start).accessibilityLabel(L10n.text("compare.start"))
                Picker(L10n.text("compare.length"), selection: $seconds) {
                    Text(L10n.format("ui.editor.duration", 3.0)).tag(3.0)
                    Text(L10n.format("ui.editor.duration", 5.0)).tag(5.0)
                }.pickerStyle(.segmented).fixedSize().onChange(of: seconds) { start = min(start, limit) }
            }
            HStack(spacing: 20) {
                Picker(L10n.text("ui.editor.interpolation"), selection: processing.interpolateFps) {
                    Text(L10n.text("ui.editor.interpolation_off")).tag(Int?.none)
                    ForEach(VideoProcessingOptions.interpolationRates, id: \.self) { rate in
                        Text(verbatim: "\(rate) fps").tag(Int?.some(rate))
                    }
                }.fixedSize()
                Picker(L10n.text("ui.output.resolution"), selection: processing.superResolution) {
                    Text(L10n.text("ui.editor.interpolation_off")).tag(SuperResolution.off)
                    ForEach(draft.availableResolutions, id: \.self) { value in Text(value.title).tag(value) }
                }.disabled(draft.availableResolutions.isEmpty)
                Picker(L10n.text("ui.output.quality"), selection: processing.quality) {
                    ForEach(draft.availableQualities, id: \.self) { value in Text(value.title).tag(value) }
                }.fixedSize().help(L10n.text("ui.output.quality_help"))
            }
        }
    }

    private var footer: some View {
        HStack {
            if rendering {
                Button(L10n.text("ui.analysis.cancel")) { store.cancelAnalysis() }
            } else {
                Button(L10n.text("compare.render")) { render() }
                    .disabled(busy || request == nil || request == playback.sample?.request)
            }
            if let sample = playback.sample, request != sample.request {
                Text(L10n.text("compare.changed")).font(.caption).foregroundStyle(.orange)
            } else {
                Text(L10n.text("compare.instructions")).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(L10n.text("ui.common.close")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
            Button(L10n.text("compare.apply")) { apply(draft.processing); dismiss() }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(busy || request == nil || request != playback.sample?.request)
        }
    }

    private func render() {
        guard let request, !busy else { return }
        playback.pause()
        failure = nil; playback.error = nil
        if store.compareVideo(draftID: draft.id, request: request, completion: { result in
            switch result {
            case .success(let sample): playback.load(sample)
            case .failure(let error):
                let issue = store.backendFailure(error)
                failure = issue.localizedDetail ?? issue.userMessage
            }
        }) == nil { failure = L10n.text("error.busy") }
    }
}
