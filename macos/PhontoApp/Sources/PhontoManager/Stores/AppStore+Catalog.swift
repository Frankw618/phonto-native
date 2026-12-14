import Foundation
import PhontoCore

extension AppStore {
    var canOpenCatalogUpgrade: Bool {
        supportsCatalogUpgrade && catalogCompatibility.canUpgrade && backendState == "ready" &&
            libraryRefreshFailure == nil && canOpenMaintenance
    }
    var canConfirmCatalogUpgrade: Bool {
        maintenancePresented && maintenanceCatalog && !maintenanceBusy && !operationActive && !quitPending &&
            !catalogUpgradeCompleted && maintenanceFailure == nil && catalogUpgradeReport?.changesRequired == true
    }

    @discardableResult func openCatalogUpgrade() -> Task<Void, Never>? {
        guard canOpenCatalogUpgrade else { return nil }
        maintenanceCatalog = true; maintenanceResources = false; maintenanceUninstall = false; maintenanceRecover = false
        maintenancePresented = true
        return previewCatalogUpgrade()
    }

    @discardableResult func previewCatalogUpgrade() -> Task<Void, Never>? {
        guard maintenancePresented, maintenanceCatalog, !maintenanceBusy, !operationActive, !quitPending else { return nil }
        maintenanceBusy = true; maintenanceFailure = nil; maintenanceMessage = nil
        catalogUpgradeReport = nil; catalogUpgradeCompleted = false; catalogUpgradeWarning = nil
        catalogReloadWarning = nil; catalogUpgradeBackupID = nil
        return Task {
            defer { maintenanceBusy = false; finishDeferredQuit() }
            do {
                let result = try await client.run(BackendArguments.upgradeCatalog(dryRun: true), command: .catalogUpgrade)
                catalogUpgradeReport = result.catalogUpgradeReport
            } catch { maintenanceFailure = backendFailure(error) }
        }
    }

    @discardableResult func confirmCatalogUpgrade() -> Task<Void, Never>? {
        guard canConfirmCatalogUpgrade, !Task.isCancelled, let report = catalogUpgradeReport else { return nil }
        maintenanceBusy = true; operationActive = true; maintenanceFailure = nil
        catalogUpgradeWarning = nil; catalogReloadWarning = nil
        let manualSelection = resourceManualSelection
        return Task {
            defer { operationActive = false; maintenanceBusy = false; finishDeferredQuit() }
            var request: AutomationManualRequest?
            do {
                request = try await manualSelection.begin(purpose: .libraryMutation, timeout: .seconds(30))
                let result = try await client.run(BackendArguments.upgradeCatalog(dryRun: false,
                    planToken: report.planToken), command: .catalogUpgrade)
                catalogUpgradeReport = result.catalogUpgradeReport
                catalogUpgradeBackupID = result.backupID
                catalogReloadWarning = result.reloadWarning
                catalogUpgradeCompleted = true
                maintenanceMessage = L10n.text(result.status == "unchanged" ? "catalog.unchanged" : "catalog.upgraded")
                notice = maintenanceMessage
            } catch {
                maintenanceFailure = backendFailure(error)
                catalogUpgradeReport = nil
            }
            // Completion cannot outrun a started writer, including caller cancellation.
            if let request {
                do { try manualSelection.complete(request, at: Date()) }
                catch {
                    let warning = backendFailure(error)
                    if catalogUpgradeCompleted { catalogUpgradeWarning = warning }
                    else if let failure = maintenanceFailure {
                        maintenanceFailure = BackendFailure(code: failure.code, message: failure.message,
                            backupID: failure.backupID, detail: [failure.detail, warning.message].compactMap { $0 }.joined(separator: "\n"))
                    } else { maintenanceFailure = warning }
                    manualSelection.abandon()
                }
            }
            // List failure remains separate from a committed migration.
            await loadLibrary()
        }
    }
}
