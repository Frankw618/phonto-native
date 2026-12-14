import SwiftUI
import PhontoCore

struct MaintenanceView: View {
    @Bindable var store: AppStore
    @State private var detailsExpanded: Bool

    init(store: AppStore, detailsExpanded: Bool = false) {
        self.store = store
        _detailsExpanded = State(initialValue: detailsExpanded)
    }

    private var title: String {
        L10n.text(store.maintenanceRecover ? "maintenance.recover_title" : store.maintenanceUninstall ? "maintenance.uninstall_title" : "maintenance.title")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title2.bold())
            Text(L10n.text(store.maintenanceRecover ? "maintenance.recover_description" : store.maintenanceUninstall ? "maintenance.uninstall_description" : "maintenance.description"))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if store.maintenanceProbeNeedsStop {
                        Button(L10n.text("automation.probe_finish")) { store.finishLocationProbeForMaintenance() }
                            .disabled(store.maintenanceBusy)
                    }
                    if store.maintenanceAutomationNeedsStop {
                        Label(L10n.text("automation.uninstall_stop"), systemImage: "clock.badge.exclamationmark")
                            .foregroundStyle(.orange)
                        Button(L10n.text("automation.uninstall_disable")) { store.stopAutomationForMaintenance() }
                            .disabled(store.maintenanceBusy)
                    }
                    if let report = store.maintenanceReport {
                        if !store.maintenanceUninstall && !store.items.isEmpty {
                            StorageBreakdown(items: store.items)
                            Divider()
                        }
                        Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 10) {
                            row(L10n.text("maintenance.managed"), "\(report.managedCount) · \(ManagedStorage.format(report.managedBytes))")
                            row(L10n.text("maintenance.backups"), ManagedStorage.format(report.backupBytes))
                            row(L10n.text("maintenance.legacy"), ManagedStorage.format(report.legacyBytes))
                            if report.orphanBytes > 0 { row(L10n.text("maintenance.orphans"), ManagedStorage.format(report.orphanBytes)) }
                            if let app = store.maintenanceApp { row(L10n.text("maintenance.application"), ManagedStorage.format(app.bytes)) }
                            row(L10n.text("maintenance.reclaimable"), ManagedStorage.format(report.reclaimableBytes))
                            if report.retainedBytes > 0 { row(L10n.text("maintenance.retained"), ManagedStorage.format(report.retainedBytes)) }
                        }
                        if store.maintenanceUninstall, let app = store.maintenanceApp {
                            Text(verbatim: app.path).font(.caption).textSelection(.enabled)
                        }
                        if !report.blockers.isEmpty {
                            Label(L10n.text(store.maintenanceUninstall ? "maintenance.blocked" : "maintenance.retained_notice"), systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                            Text(L10n.text(store.maintenanceUninstall ? "maintenance.blocked_description" : "maintenance.retained_description")).font(.callout)
                            if store.maintenanceUninstall {
                                HStack {
                                    Button(L10n.text("app.system_wallpaper")) { store.openSystemWallpaper() }
                                    Button(L10n.text("maintenance.screen_saver")) { store.openSystemScreenSaver() }
                                }
                            }
                        }
                        if !report.items.isEmpty || !report.blockers.isEmpty {
                            DisclosureGroup(L10n.text("ui.common.details"), isExpanded: $detailsExpanded) {
                                LazyVStack(alignment: .leading, spacing: 10) {
                                    if !report.blockers.isEmpty { Text(verbatim: report.blockers.joined(separator: "\n")).font(.caption).textSelection(.enabled) }
                                    ForEach(report.items, id: \.id) { item in
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(verbatim: "\(item.id) · \(ManagedStorage.format(item.bytes))").font(.caption).textSelection(.enabled)
                                            if let reason = item.reason { Text(verbatim: reason).font(.caption).foregroundStyle(.secondary) }
                                        }
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    if let failure = store.maintenanceFailure {
                        Label(failure.userMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        DisclosureGroup(L10n.text("ui.common.details")) {
                            Text(verbatim: failure.localizedDetail ?? failure.message).font(.caption).textSelection(.enabled)
                        }
                    }
                    if let message = store.maintenanceMessage { Text(message).font(.callout) }
                    Text(L10n.text("maintenance.size_note")).font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            if store.maintenanceBusy {
                HStack { ProgressView().controlSize(.small); Text(L10n.text("maintenance.working")) }
            }
            Divider()
            HStack {
                Button(L10n.text("ui.common.close")) { store.closeMaintenance() }
                    .keyboardShortcut(.cancelAction).disabled(store.maintenanceBusy)
                    .accessibilityIdentifier("maintenance-close")
                Spacer()
                if store.canRecoverUninstall && !store.maintenanceRecover {
                    Button(L10n.text("maintenance.recover")) { store.previewMaintenance(recover: true) }.disabled(store.maintenanceBusy)
                }
                Button(L10n.text("maintenance.recheck")) { store.previewMaintenance(recover: store.maintenanceRecover) }.disabled(store.maintenanceBusy)
                Button(L10n.text(store.maintenanceRecover ? "maintenance.recover_confirm" : store.maintenanceUninstall ? "maintenance.uninstall_confirm" : "maintenance.clean_confirm"), role: .destructive) {
                    store.confirmMaintenance()
                }.disabled(!store.canConfirmMaintenance)
                    .accessibilityIdentifier("maintenance-confirm")
            }
        }.padding(24).frame(width: 600, height: 520)
            .interactiveDismissDisabled(store.maintenanceBusy)
            .accessibilityIdentifier("maintenance-review")
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(verbatim: value).monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}
