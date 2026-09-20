import AppKit
import PhontoCore

extension AppStore {
    func openSystemScreenSaver() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.ScreenSaver-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }
    var canOpenMaintenance: Bool {
        !operationActive && !isReading && !isPreparing && !isAnalysisBusy && !isReordering && !quitPending &&
        !editorPresented && previewItem == nil && !maintenancePresented && deleteCandidate == nil && renameCandidate == nil && restoreCandidate == nil && adoptCandidate == nil
    }
    var canConfirmMaintenance: Bool {
        guard !maintenanceBusy, maintenanceFailure == nil, let report = maintenanceReport else { return false }
        return maintenanceUninstall ? report.blockers.isEmpty && (maintenanceRecover || maintenanceApp != nil) : report.reclaimableBytes > 0
    }
    var canRecoverUninstall: Bool {
        maintenanceReport?.items.contains { $0.kind == "uninstall_transaction" && $0.disposition == "recoverable" } == true
    }

    func openMaintenance(uninstall: Bool) {
        guard canOpenMaintenance else { return }
        maintenanceUninstall = uninstall; maintenanceRecover = false; maintenancePresented = true
        maintenanceMessage = nil
        previewMaintenance()
    }

    @discardableResult func previewMaintenance(recover: Bool = false) -> Task<Void, Never>? {
        guard maintenancePresented, !maintenanceBusy else { return nil }
        maintenanceBusy = true; maintenanceRecover = recover; maintenanceFailure = nil
        maintenanceReport = nil; maintenanceApp = nil; maintenanceMessage = nil
        return Task {
            defer { maintenanceBusy = false; finishDeferredQuit() }
            do {
                let command: BackendCommand = maintenanceUninstall ? .uninstall : .cleanup
                let result = try await client.run(BackendArguments.maintenance(uninstall: maintenanceUninstall, dryRun: true, recover: recover), command: command)
                maintenanceReport = result.report
                if maintenanceUninstall && !recover {
                    let bundle = Bundle.main.bundleURL.standardizedFileURL
                    maintenanceApp = try await Task.detached(priority: .userInitiated) {
                        let app = try UninstallFiles.snapshot(bundle)
                        try UninstallFiles.preflightRuntime(home: FileManager.default.homeDirectoryForCurrentUser)
                        return app
                    }.value
                }
            } catch { maintenanceFailure = error as? BackendFailure ?? BackendFailure(code: "internal_error", message: error.localizedDescription) }
        }
    }

    @discardableResult func confirmMaintenance() -> Task<Void, Never>? {
        guard canConfirmMaintenance, let report = maintenanceReport else { return nil }
        maintenanceBusy = true; operationActive = true; maintenanceFailure = nil
        queue.paused = true; previewItem = nil
        return Task {
            var session: UninstallSession?
            defer { session?.cancel(); operationActive = false; maintenanceBusy = false; finishDeferredQuit() }
            do {
                if maintenanceUninstall && !maintenanceRecover {
                    let prepared = try await UninstallSession.prepare()
                    session = prepared
                    try UninstallFiles.require(prepared.snapshot == maintenanceApp, "The installation changed after review. Review the uninstall again.")
                }
                let command: BackendCommand = maintenanceUninstall ? .uninstall : .cleanup
                let result = try await client.run(BackendArguments.maintenance(uninstall: maintenanceUninstall, dryRun: false,
                                                                              planToken: report.planToken, recover: maintenanceRecover), command: command)
                maintenanceReport = result.report
                if maintenanceUninstall && !maintenanceRecover && result.status == "uninstalled" && result.report?.cleanupPending == false && result.report?.blockers.isEmpty == true {
                    guard let session else { throw BackendFailure(code: "uninstall_blocked", message: "The uninstall helper is not ready.") }
                    try session.handOff()
                    queue.clearPending(); uninstallReadyToQuit = true
                    operationActive = false; maintenanceBusy = false
                    NSApp.terminate(nil)
                    return
                }
                maintenanceMessage = L10n.text(result.status == "partial" ? "maintenance.partial" : maintenanceRecover ? "maintenance.restored" : "maintenance.cleaned")
                await loadLibrary()
            } catch {
                maintenanceFailure = error as? BackendFailure ?? BackendFailure(code: "internal_error", message: error.localizedDescription)
                await loadLibrary()
            }
        }
    }

    func closeMaintenance() {
        guard !maintenanceBusy else { return }
        maintenancePresented = false; maintenanceReport = nil; maintenanceApp = nil
        maintenanceFailure = nil; maintenanceMessage = nil
    }

    func recordCleanup(_ result: BackendEvent) {
        if result.cleanup?.pending == true {
            notice = L10n.text("maintenance.cleanup_pending")
            queue.paused = true
        }
    }
}
