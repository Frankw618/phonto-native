import SwiftUI
import PhontoCore

struct VideoOutputSection: View {
    @Binding var draft: VideoDraft
    let downloading: Bool
    let requestModel: () -> Void

    private var choices: [SuperResolution] { draft.resolutionSupport.available }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 24) {
                    scaling.fixedSize()
                    Spacer(minLength: 0)
                    quality.fixedSize()
                }
                VStack(alignment: .leading, spacing: 8) { scaling; quality }
            }
            let model = draft.resolutionSupport.model
            if model == .downloadRequired || model == .downloading {
                HStack(spacing: 8) {
                    if downloading { ProgressView().controlSize(.small) }
                    Button(L10n.text(model == .downloadRequired ? "ui.output.download" : "ui.output.check_model"), action: requestModel)
                        .disabled(downloading)
                    Text(L10n.text(downloading ? "ui.output.downloading" : "ui.output.model"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if choices.isEmpty {
                Text(L10n.text("ui.output.unsupported"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let estimate = draft.estimatedOutput() {
                Label(estimate.summary, systemImage: "film")
                    .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    .accessibilityLabel(L10n.format("ui.output.estimate", estimate.summary))
                    .help(L10n.text("ui.output.estimate_help"))
                Text(estimate.spaceSummary)
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let hdr = draft.hdrFormat {
                Label(L10n.format("ui.output.hdr", hdr.title), systemImage: "sun.max")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            let tiled = (draft.encodedWidth ?? draft.width) > 1920 || (draft.encodedHeight ?? draft.height) > 1080
            if draft.processing.superResolution != .off,
               tiled || draft.width * draft.height * pow(draft.processing.superResolution.scale, 2) > 3840 * 2160 {
                Text(L10n.text(tiled ? "ui.output.tiled" : "ui.output.large")).font(.caption).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var scaling: some View {
        Picker(L10n.text("ui.output.resolution"), selection: $draft.processing.superResolution) {
            Text(L10n.text("ui.editor.interpolation_off")).tag(SuperResolution.off)
            ForEach(choices, id: \.self) { mode in
                Text(verbatim: "\(mode.isFast ? L10n.format("ui.output.fast", mode.factor) : mode.factor) · \(draft.outputDimensions(for: mode))")
                    .tag(mode)
            }
        }
        .pickerStyle(.menu)
        .disabled(choices.isEmpty)
        .help(L10n.text("ui.output.resolution_help"))
    }

    private var quality: some View {
        Picker(L10n.text("ui.output.quality"), selection: $draft.processing.quality) {
            ForEach(EncodingQuality.allCases, id: \.self) { quality in
                Text(quality.title).tag(quality)
            }
        }
        .pickerStyle(.segmented)
        .help(L10n.text("ui.output.quality_help"))
    }
}
