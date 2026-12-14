import SwiftUI
import PhontoCore

struct AutomationRuleDraftEditor: View {
    @Binding var rule: AutomationRuleDraft
    let items: [WallpaperItem]
    var thumbnailGeneration: UUID = LibraryThumbnailCache.defaultGeneration
    var solarDay: SolarTimelineDay?
    let position: Int
    let canMoveUp: Bool
    let canMoveDown: Bool
    let moveUp: () -> Void
    let moveDown: () -> Void
    let remove: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text(L10n.format("automation.rule_number", position)).font(.headline)
                Spacer()
                Button(L10n.text("automation.priority_up"), systemImage: "arrow.up", action: moveUp)
                    .disabled(!canMoveUp)
                Button(L10n.text("automation.priority_down"), systemImage: "arrow.down", action: moveDown)
                    .disabled(!canMoveDown)
                Button(L10n.text("ui.common.delete"), role: .destructive, action: remove)
            }.controlSize(.small)
            WallpaperSelectionView(selectedID: $rule.targetID, items: items,
                                   thumbnailGeneration: thumbnailGeneration)
            Form {
                Picker(L10n.text("automation.trigger"), selection: $rule.kind) {
                    Text(L10n.text("automation.kind_appearance")).tag(AutomationRuleDraft.Kind.appearance)
                    Text(L10n.text("automation.kind_daily")).tag(AutomationRuleDraft.Kind.daily)
                    Text(L10n.text("automation.kind_solar")).tag(AutomationRuleDraft.Kind.solar)
                }
                switch rule.kind {
                case .appearance:
                    Picker(L10n.text("automation.appearance"), selection: $rule.appearance) {
                        Text(L10n.text("automation.enter_dark")).tag(AutomationAppearance.dark)
                        Text(L10n.text("automation.enter_light")).tag(AutomationAppearance.light)
                    }
                case .daily:
                    DatePicker(L10n.text("automation.time"), selection: timeBinding, displayedComponents: .hourAndMinute)
                case .solar:
                    EmptyView()
                }
            }.formStyle(.columns)
            if rule.kind == .solar {
                SolarTimelineEditor(day: solarDay,
                    selection: SolarTimelineSelection(degrees: rule.solarAltitudeDegrees, direction: rule.solarDirection)) {
                    rule.solarAltitudeDegrees = $0.degrees
                    rule.solarDirection = $0.direction
                }
            }
        }
    }

    private var timeBinding: Binding<Date> {
        Binding(get: {
            Calendar.current.date(bySettingHour: rule.hour, minute: rule.minute, second: 0, of: Date()) ?? Date()
        }, set: {
            rule.hour = Calendar.current.component(.hour, from: $0)
            rule.minute = Calendar.current.component(.minute, from: $0)
        })
    }
}
