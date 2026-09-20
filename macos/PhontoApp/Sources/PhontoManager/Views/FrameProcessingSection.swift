import SwiftUI
import PhontoCore

struct FrameProcessingSection: View {
    @Binding var tidyFrames: Bool
    @Binding var interpolateFps: Int?
    let analysis: FrameAnalysis?
    let message: String?
    let analyzing: Bool
    let fraction: Double?
    let canAnalyze: Bool
    let analyze: () -> Void
    let cancel: () -> Void

    /// Interpolation displays tidying as enabled without changing the saved choice.
    private var tidyToggle: Binding<Bool> {
        Binding(get: { tidyFrames || interpolateFps != nil }, set: { tidyFrames = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Toggle(L10n.text("ui.editor.tidy"), isOn: tidyToggle)
                    .toggleStyle(.checkbox)
                    .disabled(interpolateFps != nil)
                    .help(L10n.text("ui.editor.tidy_help"))
                Spacer()
                Button(analyzing ? L10n.text("ui.editor.analyzing") : L10n.text("ui.editor.analyze_frames"), action: analyze)
                    .disabled(!canAnalyze)
                    .help(L10n.text("ui.editor.analyze_help"))
            }
            if analyzing {
                HStack {
                    ProgressView(value: fraction ?? 0).controlSize(.small)
                        .accessibilityLabel(L10n.text("ui.editor.analysis_progress"))
                    Button(L10n.text("ui.analysis.cancel"), action: cancel).font(.caption)
                }
            }
            if let analysis {
                Text(analysis.summary).font(.caption)
                    .foregroundStyle(analysis.recommendTidy ? .orange : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let message {
                Text(message).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Picker(L10n.text("ui.editor.interpolation"), selection: $interpolateFps) {
                    Text(L10n.text("ui.editor.interpolation_off")).tag(Int?.none)
                    Text("120 fps").tag(Int?.some(120))
                    Text("240 fps").tag(Int?.some(240))
                }
                .pickerStyle(.segmented).fixedSize()
                .accessibilityLabel(L10n.text("ui.editor.interpolation_accessibility"))
                .help(L10n.text("ui.editor.interpolation_help"))
                Spacer()
            }
            if interpolateFps != nil {
                Text(L10n.text("ui.editor.interpolation_description"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
