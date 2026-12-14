import SwiftUI
import PhontoCore

struct ResourceMaintenanceView: View {
    @Bindable var store: AppStore
    @State private var detailsExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L10n.text("resources.title")).font(.title2).fontWeight(.semibold)
            Text(L10n.text("resources.description")).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let report = store.resourceMaintenanceReport {
                        Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 10) {
                            if store.resourceMaintenancePartial {
                                summaryRow(L10n.text("resources.updated_count"), String(report.completedCount))
                                summaryRow(L10n.text("resources.remaining_count"), String(report.protectCount + report.repairCount - report.completedCount))
                            } else {
                                summaryRow(L10n.text(store.resourceMaintenanceCompleted ? "resources.protected_count" : "resources.protect_count"), String(report.protectCount))
                                summaryRow(L10n.text(store.resourceMaintenanceCompleted ? "resources.restored_count" : "resources.repair_count"), String(report.repairCount))
                                summaryRow(L10n.text("resources.write_size"), ManagedStorage.format(report.writeBytes))
                                summaryRow(L10n.text("resources.durable_size"), ManagedStorage.format(report.durableBytes))
                            }
                        }
                        if report.blockedCount > 0 {
                            Label(L10n.text("resources.blocked"), systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        }
                        if report.unavailableCount > 0 {
                            Text(L10n.format("resources.unavailable", report.unavailableCount))
                                .font(.callout).fixedSize(horizontal: false, vertical: true)
                        }
                        if !report.hasChanges && report.blockedCount == 0 && report.unavailableCount == 0 {
                            Label(L10n.text("resources.already_protected"), systemImage: "checkmark.shield")
                        }
                        if !report.items.isEmpty {
                            DisclosureGroup(L10n.text("ui.common.details"), isExpanded: $detailsExpanded) {
                                LazyVStack(alignment: .leading, spacing: 12) {
                                    ForEach(report.items) { item in
                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(alignment: .firstTextBaseline) {
                                                Text(verbatim: item.name).lineLimit(2)
                                                Spacer(minLength: 12)
                                                Text(actionTitle(item.action))
                                                    .foregroundStyle(.secondary)
                                            }
                                            if let reason = item.reason {
                                                Text(verbatim: reason).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                            }
                                        }.frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }.padding(.top, 8)
                            }
                        }
                    }
                    if let failure = store.maintenanceFailure {
                        Label(failure.userMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        DisclosureGroup(L10n.text("ui.common.details")) {
                            Text(verbatim: failure.localizedDetail ?? failure.message).font(.caption).textSelection(.enabled)
                        }
                    }
                    if let message = store.maintenanceMessage {
                        Label(message, systemImage: store.resourceMaintenancePartial ? "exclamationmark.triangle" : "checkmark.circle")
                            .font(.callout).foregroundStyle(store.resourceMaintenancePartial ? Color.orange : Color.primary)
                    }
                    if let detail = store.resourceMaintenanceReport?.failure {
                        DisclosureGroup(L10n.text("ui.common.details")) {
                            Text(verbatim: detail).font(.caption).textSelection(.enabled)
                        }
                    }
                    if let warning = store.resourceMaintenanceWarning {
                        postCommitWarning(L10n.text("resources.automation_warning"), detail: warning.localizedDetail ?? warning.message)
                    }
                    if let warning = store.resourcePlaybackReloadWarning {
                        postCommitWarning(L10n.text("resources.reload_warning"), detail: warning)
                    }
                    if store.resourceMaintenanceCompleted && store.libraryRefreshFailure != nil {
                        Text(L10n.text("resources.refresh_failed")).font(.callout).foregroundStyle(.orange)
                    }
                    Text(L10n.text("resources.size_note")).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            if store.maintenanceBusy {
                HStack { ProgressView().controlSize(.small); Text(L10n.text(store.operationActive ? "resources.working" : "resources.checking")) }
                    .accessibilityElement(children: .combine)
            }
            Divider()
            HStack {
                Button(L10n.text("ui.common.close")) { store.closeMaintenance() }
                    .keyboardShortcut(.cancelAction).disabled(store.maintenanceBusy)
                Spacer()
                Button(L10n.text("maintenance.recheck")) { store.previewResourceMaintenance() }
                    .disabled(store.maintenanceBusy || store.quitPending)
                Button(confirmTitle) { store.confirmResourceMaintenance() }
                    .keyboardShortcut(.defaultAction).disabled(!store.canConfirmResourceMaintenance)
                    .accessibilityIdentifier("resource-maintenance-confirm")
            }
        }.padding(24).frame(width: 560, height: 510)
            .interactiveDismissDisabled(store.maintenanceBusy)
            .accessibilityIdentifier("resource-maintenance-review")
    }

    private var confirmTitle: String {
        guard let report = store.resourceMaintenanceReport else { return L10n.text("resources.confirm") }
        if report.repairCount == 0 { return L10n.text("resources.confirm_protect") }
        if report.protectCount == 0 { return L10n.text("resources.confirm_restore") }
        return L10n.text("resources.confirm")
    }

    private func actionTitle(_ action: ResourceMaintenanceReport.Item.Action) -> String {
        switch action {
        case .protect: L10n.text("resources.action.protect")
        case .repair: L10n.text("resources.action.repair")
        case .none: L10n.text("resources.action.none")
        case .unavailable: L10n.text("resources.action.unavailable")
        case .blocked: L10n.text("resources.action.blocked")
        }
    }

    private func summaryRow(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(verbatim: title).foregroundStyle(.secondary)
            Text(verbatim: value).monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func postCommitWarning(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            DisclosureGroup(L10n.text("ui.common.details")) {
                Text(verbatim: detail).font(.caption).textSelection(.enabled)
            }
        }
    }
}
