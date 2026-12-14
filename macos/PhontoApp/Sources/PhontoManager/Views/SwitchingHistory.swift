import SwiftUI
import PhontoCore

struct SwitchingHistory: View {
    let model: AutomationViewModel
    let library: AppStore
    @Environment(\.dismiss) private var dismiss

    static func completionTime(_ date: Date, language: AppLanguage = .current) -> String {
        date.formatted(.dateTime.locale(language.locale).month().day().hour().minute().second())
    }

    static func reason(_ event: AutomationOccurrence, in document: AutomationDocument) -> String {
        if event.alignmentRequestID != nil { return L10n.text("history.alignment") }
        // Never assign the label of an edited trigger to an older occurrence.
        for preset in document.presets {
            if let rule = preset.rules.first(where: { $0.id == event.ruleID && $0.targetID == event.targetID &&
                $0.activatedAt <= event.scheduledAt }) { return rule.trigger.summary }
        }
        return L10n.text(event.solarEventID != nil ? "history.solar" : "history.previous_rule")
    }

    var body: some View {
        let results = Array((model.runtime?.recentResults ?? []).suffix(20).reversed())
        let names = Dictionary(uniqueKeysWithValues: library.items.map { ($0.id, $0.name) })
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L10n.text("history.title")).font(.title2.bold())
                Spacer()
                Button(L10n.text("ui.common.done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
            Text(L10n.text("history.scope")).font(.callout).foregroundStyle(.secondary)
            if results.isEmpty {
                ContentUnavailableView(L10n.text("history.empty"), systemImage: "clock")
            } else {
                List(results.indices, id: \.self) { index in
                    let result = results[index]
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(names[result.occurrence.targetID] ?? L10n.format("history.removed", String(result.occurrence.targetID.prefix(8))))
                                .font(.headline).lineLimit(2)
                            Spacer()
                            status(result.outcome)
                        }
                        HStack {
                            Text(Self.reason(result.occurrence, in: model.document))
                            Spacer()
                            Text(verbatim: Self.completionTime(result.completedAt)).monospacedDigit()
                        }.font(.callout).foregroundStyle(.secondary)
                        if let message = result.message, !message.isEmpty {
                            DisclosureGroup(L10n.text("ui.common.details")) {
                                Text(message).textSelection(.enabled).font(.caption)
                            }
                        }
                    }.padding(.vertical, 6)
                }.listStyle(.inset)
            }
        }.padding(20).frame(width: 600, height: 475)
    }

    @ViewBuilder private func status(_ value: AutomationOutcome) -> some View {
        switch value {
        case .applied: Label(L10n.text("history.applied"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .skipped: Label(L10n.text("history.skipped"), systemImage: "equal.circle").foregroundStyle(.secondary)
        case .failed: Label(L10n.text("history.failed"), systemImage: "xmark.circle").foregroundStyle(.red)
        case .uncertain: Label(L10n.text("history.uncertain"), systemImage: "questionmark.circle").foregroundStyle(.orange)
        }
    }
}
