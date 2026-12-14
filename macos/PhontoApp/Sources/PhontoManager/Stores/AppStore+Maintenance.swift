import AppKit
import PhontoCore

extension AppStore {
    func openSystemScreenSaver() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.ScreenSaver-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }
    var canOpenMaintenance: Bool {
        !operationActive && !isReading && !isPreparing && !isAnalysisBusy && !isReordering && !quitPending &&
        !collectionsPresented && !editorPresented && previewItem == nil && !maintenancePresented && deleteCandidate == nil && renameCandidate == nil && restoreCandidate == nil && adoptCandidate == nil
    }
    var canConfirmMaintenance: Bool {
        guard !maintenanceResources, !maintenanceCatalog, !maintenanceBusy, !maintenanceAutomationNeedsStop, !maintenanceProbeNeedsStop, maintenanceFailure == nil, let report = maintenanceReport else { return false }
        return maintenanceUninstall ? report.blockers.isEmpty && (maintenanceRecover || maintenanceApp != nil) : report.items.contains { $0.disposition == "remove" }
    }
    var canRecoverUninstall: Bool {
        maintenanceReport?.items.contains { $0.kind == "uninstall_transaction" && $0.disposition == "recoverable" } == true
    }

    func openMaintenance(uninstall: Bool) {
        guard canOpenMaintenance else { return }
        maintenanceResources = false
        maintenanceCatalog = false
        maintenanceUninstall = uninstall; maintenanceRecover = false; maintenancePresented = true
        maintenanceMessage = nil
        previewMaintenance()
    }

    @discardableResult func previewMaintenance(recover: Bool = false) -> Task<Void, Never>? {
        guard maintenancePresented, !maintenanceResources, !maintenanceCatalog, !maintenanceBusy else { return nil }
        maintenanceBusy = true; maintenanceRecover = recover; maintenanceFailure = nil
        maintenanceAutomationNeedsStop = maintenanceUninstall && automationStatus() != .notRegistered
        maintenanceProbeNeedsStop = maintenanceUninstall && (![.notRegistered, .notFound].contains(locationProbeStatus()) || locationProbeHasRetainedState())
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
                if maintenanceUninstall, ![.notRegistered, .notFound].contains(locationProbeStatus()) || locationProbeHasRetainedState() {
                    maintenanceProbeNeedsStop = true
                    throw BackendFailure(code: "automation_blocked", message: "Finish the explicit location probe before uninstalling.")
                }
                if maintenanceUninstall, automationStatus() != .notRegistered {
                    maintenanceAutomationNeedsStop = true
                    throw BackendFailure(code: "automation_blocked", message: "Disable automatic switching and remove its background registration before uninstalling.")
                }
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
                    stopPending()
                    preferences?.removeObject(forKey: LibraryPreferences.key)
                    uninstallReadyToQuit = true
                    operationActive = false; maintenanceBusy = false
                    NSApp.terminate(nil)
                    return
                }
                maintenanceMessage = L10n.text(result.status == "partial" ? "maintenance.partial" : maintenanceRecover ? "maintenance.restored" : "maintenance.cleaned")
                if result.reloadWarning != nil { maintenanceMessage = L10n.text("ui.notice.reload_warning") }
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
        maintenanceCatalog = false; catalogUpgradeReport = nil; catalogUpgradeCompleted = false
        catalogUpgradeWarning = nil; catalogReloadWarning = nil; catalogUpgradeBackupID = nil
        maintenanceResources = false; resourceMaintenanceIDs = []; resourceMaintenanceReport = nil
        resourceMaintenanceCompleted = false
        resourceMaintenancePartial = false
        resourceMaintenanceWarning = nil
        resourcePlaybackReloadWarning = nil
        maintenanceFailure = nil; maintenanceMessage = nil
        maintenanceAutomationNeedsStop = false
        maintenanceProbeNeedsStop = false
    }

    @discardableResult func stopAutomationForMaintenance() -> Task<Void, Never>? {
        guard maintenancePresented, maintenanceUninstall, !maintenanceBusy, !operationActive else { return nil }
        maintenanceBusy = true; maintenanceFailure = nil
        return Task {
            do {
                try await stopAutomation()
                maintenanceAutomationNeedsStop = automationStatus() != .notRegistered
                maintenanceBusy = false
                await previewMaintenance(recover: maintenanceRecover)?.value
            } catch {
                maintenanceFailure = error as? BackendFailure ?? BackendFailure(code: "automation_error", message: error.localizedDescription)
                maintenanceBusy = false
            }
            finishDeferredQuit()
        }
    }

    @discardableResult func finishLocationProbeForMaintenance() -> Task<Void, Never>? {
        guard maintenancePresented, maintenanceUninstall, !maintenanceBusy, !operationActive else { return nil }
        maintenanceBusy = true; maintenanceFailure = nil
        return Task {
            do {
                try await finishLocationProbe()
                maintenanceProbeNeedsStop = ![.notRegistered, .notFound].contains(locationProbeStatus()) || locationProbeHasRetainedState()
                maintenanceBusy = false
                await previewMaintenance(recover: maintenanceRecover)?.value
            } catch {
                maintenanceFailure = error as? BackendFailure ?? BackendFailure(code: "automation_error", message: error.localizedDescription)
                maintenanceBusy = false
            }
            finishDeferredQuit()
        }
    }

    func recordCleanup(_ result: BackendEvent) {
        var warnings: [String] = []
        if result.cleanup?.pending == true {
            warnings.append(L10n.text("maintenance.cleanup_pending"))
            queue.paused = true
        }
        if result.reloadWarning != nil { warnings.append(L10n.text("ui.notice.reload_warning")) }
        if !warnings.isEmpty { notice = warnings.joined(separator: " ") }
    }
}
