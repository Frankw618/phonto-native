import SwiftUI
import PhontoCore

struct LoopAnalysisSection: View {
    let draft: VideoDraft
    let analyzing: Bool
    let fraction: Double?
    let canAnalyze: Bool
    let finishing: Bool
    let analyze: () -> Void
    let cancel: () -> Void
    let apply: (LoopCandidate) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.text("ui.loop.title")).font(.headline)
                Spacer()
                Button(analyzing ? L10n.text("ui.loop.finding") : L10n.text("ui.loop.find"), action: analyze)
                    .disabled(!canAnalyze)
                    .accessibilityLabel(L10n.text("ui.loop.find"))
                    .help(L10n.text("ui.loop.help"))
            }
            Text(draft.edit.end - draft.edit.start < 2 ? L10n.text("ui.loop.short_selection") :
                    L10n.text("ui.loop.description"))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if analyzing {
                HStack {
                    ProgressView(value: fraction ?? 0).controlSize(.small).accessibilityLabel(L10n.text("ui.loop.progress"))
                    Button(L10n.text("ui.analysis.cancel"), action: cancel).font(.caption)
                }
            } else if finishing {
                Text(L10n.text("ui.analysis.finishing")).font(.caption).foregroundStyle(.secondary)
            }
            if draft.loopAnalysisIsCurrent, let analysis = draft.loopAnalysis {
                if let seam = draft.currentLoopSeam {
                    Text(LoopAnalysis.seamSummary(seam)).font(.callout)
                        .foregroundStyle(seam >= LoopAnalysis.usableSeam ? Color.primary : Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(analysis.candidates) { candidate in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(L10n.format("ui.loop.range", candidate.startSeconds, candidate.endSeconds))
                                    .monospacedDigit()
                                if candidate.matches(draft.edit) {
                                    Text(L10n.text("ui.loop.current_selection")).font(.caption2).padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(.tint.opacity(0.15), in: Capsule())
                                }
                            }
                            Text(L10n.format("ui.loop.match", candidate.duration, candidate.score * 100))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(candidate.matches(draft.edit) ? L10n.text("ui.loop.applied") : L10n.text("ui.loop.apply")) { apply(candidate) }
                            .disabled(analyzing || finishing || candidate.matches(draft.edit))
                            .accessibilityLabel(L10n.format("ui.loop.apply_accessibility", candidate.startSeconds, candidate.endSeconds))
                    }.padding(10).background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                }
                if let reason = analysis.emptyReason {
                    Text(reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let message = draft.loopAnalysisMessage {
                Text(message).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(.vertical, 4)
    }
}
