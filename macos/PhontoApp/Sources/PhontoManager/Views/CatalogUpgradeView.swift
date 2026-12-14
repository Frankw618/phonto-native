import SwiftUI
import PhontoCore

struct CatalogUpgradeView: View {
    @Bindable var store: AppStore

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L10n.text("catalog.title")).font(.title2.bold())
            Text(L10n.text("catalog.review_description")).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let report = store.catalogUpgradeReport {
                        Text(L10n.format("catalog.version_change", String(report.fromVersion), String(report.toVersion)))
                            .font(.headline).textSelection(.enabled)
                            .accessibilityIdentifier("catalog-upgrade-version")
                        Text(L10n.format("catalog.preserved_count", String(report.managedCount)))
                        if !report.changesRequired { Text(L10n.text("catalog.unchanged")) }
                    }
                    if let failure = store.maintenanceFailure {
                        Label(failure.userMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        details(failure.localizedDetail ?? failure.message)
                    }
                    if let message = store.maintenanceMessage { Text(message).font(.callout) }
                    if let warning = store.catalogUpgradeWarning {
                        warningLabel(L10n.text("resources.automation_warning"))
                        details(warning.localizedDetail ?? warning.message)
                    }
                    if let warning = store.catalogReloadWarning {
                        warningLabel(L10n.text("resources.reload_warning")); details(warning)
                    }
                    if store.catalogUpgradeCompleted && store.libraryRefreshFailure != nil {
                        warningLabel(L10n.text("catalog.refresh_failed"))
                    }
                    if let backup = store.catalogUpgradeBackupID {
                        DisclosureGroup(L10n.text("catalog.backup")) { Text(verbatim: backup).font(.caption).textSelection(.enabled) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            if store.maintenanceBusy {
                HStack { ProgressView().controlSize(.small); Text(L10n.text(store.operationActive ? "catalog.working" : "resources.checking")) }
            }
            Divider()
            HStack {
                Button(L10n.text("ui.common.close")) { store.closeMaintenance() }
                    .keyboardShortcut(.cancelAction).disabled(store.maintenanceBusy)
                Spacer()
                Button(L10n.text("maintenance.recheck")) { store.previewCatalogUpgrade() }
                    .disabled(store.maintenanceBusy || store.quitPending || store.catalogUpgradeCompleted)
                Button(L10n.text("catalog.confirm")) { store.confirmCatalogUpgrade() }
                    .keyboardShortcut(.defaultAction).disabled(!store.canConfirmCatalogUpgrade)
                    .accessibilityIdentifier("catalog-upgrade-confirm")
            }
        }.padding(24).frame(width: 580, height: 440)
            .interactiveDismissDisabled(store.maintenanceBusy).accessibilityIdentifier("catalog-upgrade-review")
    }

    private func details(_ value: String) -> some View {
        DisclosureGroup(L10n.text("ui.common.details")) { Text(verbatim: value).font(.caption).textSelection(.enabled) }
    }
    private func warningLabel(_ value: String) -> some View {
        Label(value, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
    }
}
