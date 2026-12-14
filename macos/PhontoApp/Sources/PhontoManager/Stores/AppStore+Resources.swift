import Foundation
import PhontoCore

extension AppStore {
    var canOpenResourceMaintenance: Bool {
        supportsResourceMaintenance && backendState == "ready" && libraryRefreshFailure == nil &&
        !items.isEmpty && canOpenMaintenance
    }

    var missingResourceCount: Int { items.filter { $0.resourceState == "missing" }.count }
    var unprotectedResourceCount: Int { items.filter { $0.protectionState == "unprotected" }.count }
    var resourcesNeedAttention: Bool {
        supportsResourceMaintenance && (missingResourceCount > 0 || unprotectedResourceCount > 0 ||
            items.contains { $0.protectionState == "unsafe" })
    }

    var canConfirmResourceMaintenance: Bool {
        maintenancePresented && maintenanceResources && !maintenanceBusy && !operationActive && !quitPending &&
        !resourceMaintenanceCompleted && maintenanceFailure == nil && resourceMaintenanceReport?.canConfirm == true
    }

    @discardableResult func openResourceMaintenance(ids: [String] = []) -> Task<Void, Never>? {
        guard canOpenResourceMaintenance, Set(ids).count == ids.count,
              ids.allSatisfy({ id in items.contains { $0.id == id } }) else { return nil }
        maintenanceResources = true; maintenanceCatalog = false; maintenanceUninstall = false; maintenanceRecover = false
        resourceMaintenanceIDs = ids
        maintenancePresented = true
        return previewResourceMaintenance()
    }

    @discardableResult func previewResourceMaintenance() -> Task<Void, Never>? {
        guard maintenancePresented, maintenanceResources, !maintenanceBusy, !operationActive, !quitPending else { return nil }
        maintenanceBusy = true; maintenanceFailure = nil; maintenanceMessage = nil
        resourceMaintenanceReport = nil; resourceMaintenanceCompleted = false; resourceMaintenanceWarning = nil
        resourcePlaybackReloadWarning = nil
        resourceMaintenancePartial = false
        let ids = resourceMaintenanceIDs
        return Task {
            defer { maintenanceBusy = false; finishDeferredQuit() }
            do {
                let result = try await client.run(BackendArguments.maintainResources(ids: ids, dryRun: true), command: .resources)
                resourceMaintenanceReport = result.resourceReport
            } catch { maintenanceFailure = backendFailure(error) }
        }
    }

    @discardableResult func confirmResourceMaintenance() -> Task<Void, Never>? {
        guard canConfirmResourceMaintenance, !Task.isCancelled, let report = resourceMaintenanceReport else { return nil }
        maintenanceBusy = true; operationActive = true; maintenanceFailure = nil
        resourceMaintenanceWarning = nil
        resourcePlaybackReloadWarning = nil
        let ids = resourceMaintenanceIDs, manualSelection = resourceManualSelection
        return Task {
            defer { operationActive = false; maintenanceBusy = false; finishDeferredQuit() }
            var request: AutomationManualRequest?
            do {
                request = try await manualSelection.begin(purpose: .libraryMutation, timeout: .seconds(30))
                let result = try await client.run(BackendArguments.maintainResources(ids: ids, dryRun: false,
                    planToken: report.planToken), command: .resources)
                resourceMaintenanceReport = result.resourceReport
                resourcePlaybackReloadWarning = result.reloadWarning
                resourceMaintenanceCompleted = true
                resourceMaintenancePartial = result.status == "partial"
                if resourceMaintenancePartial, let resultReport = result.resourceReport {
                    maintenanceMessage = L10n.format("resources.partial", resultReport.completedCount,
                        resultReport.protectCount + resultReport.repairCount)
                } else if result.status == "unchanged" {
                    maintenanceMessage = L10n.text("resources.unchanged")
                } else if report.repairCount == 0 {
                    maintenanceMessage = L10n.text("resources.protected")
                } else if report.protectCount == 0 {
                    maintenanceMessage = L10n.text("resources.restored")
                } else {
                    maintenanceMessage = L10n.text("resources.completed")
                }
                notice = maintenanceMessage
            } catch {
                maintenanceFailure = backendFailure(error)
                // Any failure invalidates the reviewed token. A retry starts with a new preview.
                resourceMaintenanceReport = nil
            }
            // The same barrier excludes the background agent's repair/activation
            // chain. BackendClient drains a started writer even after cancellation;
            // only its terminal outcome permits this completion acknowledgment.
            if let request {
                do { try manualSelection.complete(request, at: Date()) }
                catch {
                    let warning = error as? BackendFailure ?? BackendFailure(code: "automation_blocked", message: error.localizedDescription)
                    if resourceMaintenanceCompleted { resourceMaintenanceWarning = warning }
                    else if let failure = maintenanceFailure {
                        maintenanceFailure = BackendFailure(code: failure.code, message: failure.message,
                            backupID: failure.backupID, detail: [failure.detail, warning.message].compactMap { $0 }.joined(separator: "\n"))
                    } else { maintenanceFailure = warning }
                    manualSelection.abandon()
                }
            }
            // A committed repair remains successful when this read fails.
            // loadLibrary retains a separate refresh error and mutation gate.
            await loadLibrary()
        }
    }
}
