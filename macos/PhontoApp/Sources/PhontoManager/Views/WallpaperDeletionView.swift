import Foundation
import SwiftUI
import PhontoCore

struct WallpaperDeletionView: View {
    @Bindable var store: AppStore
    @Bindable var automation: AutomationViewModel
    @State private var model: WallpaperDeletionModel

    init(item: WallpaperItem, store: AppStore, automation: AutomationViewModel) {
        self.store = store; self.automation = automation
        // This snapshot belongs to one confirmation. Loading references remains
        // an explicit read in the view task; construction performs no work.
        _model = State(initialValue: WallpaperDeletionModel(item: item, automation: automation, replacement: store.replacementReview))
    }

    private var availableReplacements: [WallpaperItem] {
        store.items.filter { $0.id != model.item.id && $0.isAvailableAsAutomationTarget }
    }

    private var emptyPresetNames: String {
        let formatter = ListFormatter()
        formatter.locale = AppLanguage.current.locale
        return formatter.string(from: model.emptyPresetNames) ?? model.emptyPresetNames.joined(separator: ", ")
    }

    var body: some View {
        @Bindable var model = self.model
        let replacements = availableReplacements
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                Text(L10n.text(model.replacement == nil ? "ui.library.delete_title" : "reprocess.confirm"))
                    .font(.title2.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                if let replacement = model.replacement {
                    Text(L10n.format("reprocess.details", replacement.replacement.name))
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                Text(L10n.text("deletion.undo_hint")).font(.caption).foregroundStyle(.secondary)
                Text(model.item.deletionConfirmationMessage)
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !model.loaded, model.failure == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.text("deletion.loading")).font(.callout).foregroundStyle(.secondary)
                }
            }

            if !model.choices.isEmpty || model.failure != nil || model.rulesWereSaved {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if model.rulesWereSaved {
                            Label(L10n.text("deletion.rules_saved"), systemImage: "checkmark.circle")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        if let failure = model.failure {
                            ErrorBanner(error: failure, isExpanded: $model.detailsExpanded)
                        }
                        if !model.emptyPresetNames.isEmpty {
                            Label(L10n.format("deletion.empty_presets", emptyPresetNames),
                                  systemImage: "exclamationmark.triangle")
                                .font(.callout).foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if model.disablesAutomation {
                            Label(L10n.text("deletion.disables_automation"), systemImage: "clock.badge.exclamationmark")
                                .font(.callout).foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if model.replacement != nil, !model.choices.isEmpty {
                            ForEach(model.choices) { choice in
                                Label(choice.presetName + " · " + choice.trigger.summary, systemImage: "arrow.right.circle")
                                    .font(.callout)
                            }
                        }
                        if !model.choices.isEmpty && model.replacement == nil {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(L10n.text("deletion.references_title")).font(.headline)
                                Text(L10n.text("deletion.references_help"))
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                            ForEach($model.choices) { $choice in
                                VStack(alignment: .leading, spacing: 16) {
                                    WallpaperDeletionChoiceRow(choice: $choice, replacements: replacements,
                                                               thumbnailGeneration: store.thumbnailGeneration)
                                        .disabled(model.busy || !model.loaded)
                                    if choice.id != model.choices.last?.id { Divider() }
                                }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: model.choices.isEmpty ? 80 : 160,
                       idealHeight: model.choices.isEmpty ? 120 : 280, maxHeight: 400)
            }

            if model.busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.text("deletion.working")).font(.callout).foregroundStyle(.secondary)
                }
            }
            Divider()
            HStack(spacing: 12) {
                if !model.loaded, model.failure != nil {
                    Button(L10n.text("deletion.review_again")) { model.reviewAgain(library: store, automation: automation) }
                        .disabled(model.busy || store.operationActive || store.isReading || store.quitPending || automation.busy)
                }
                Spacer()
                Button(L10n.text("ui.common.cancel")) { store.deleteCandidate = nil }
                    .keyboardShortcut(.cancelAction).disabled(model.busy)
                    .accessibilityIdentifier("wallpaper-deletion-cancel")
                Button(L10n.text(model.replacement == nil ? "ui.common.delete" : "reprocess.confirm"), role: .destructive) {
                    _ = model.confirm(library: store, automation: automation)
                }
                .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                .disabled(model.busy || !model.loaded || !model.canConfirm(items: store.items) ||
                          !store.mayMutate || automation.busy || automation.hasPresentedEditor)
                .accessibilityIdentifier("wallpaper-deletion-confirm")
            }
        }
        .padding(24)
        .frame(minWidth: 560, idealWidth: 660, maxWidth: 760)
        .interactiveDismissDisabled(model.busy)
        .accessibilityIdentifier("wallpaper-deletion-review")
        .task { model.load() }
    }
}

private struct WallpaperDeletionChoiceRow: View {
    @Binding var choice: WallpaperDeletionChoice
    let replacements: [WallpaperItem]
    let thumbnailGeneration: UUID

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(choice.presetName).font(.headline).lineLimit(2)
                        .help(choice.presetName)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(L10n.format("automation.rule_number", choice.ruleNumber))
                        .font(.caption).foregroundStyle(.secondary).fixedSize()
                }
                Text(choice.trigger.summary).font(.callout).foregroundStyle(.secondary)
            }
            Picker(L10n.text("deletion.rule_action"), selection: $choice.action) {
                Text(L10n.text("deletion.remove_rule")).tag(WallpaperDeletionChoice.Action.removeRule)
                Text(L10n.text("deletion.replace_wallpaper")).tag(WallpaperDeletionChoice.Action.replaceWallpaper)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize(horizontal: true, vertical: false)
            if choice.action == .replaceWallpaper {
                WallpaperSelectionView(selectedID: $choice.replacementID, items: replacements,
                                       thumbnailGeneration: thumbnailGeneration)
                if replacements.isEmpty {
                    Text(L10n.text("deletion.no_replacements"))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
