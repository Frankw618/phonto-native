import AppKit
import SwiftUI
import PhontoCore

@main
enum PhontoEntry {
    @MainActor static func main() {
        let defaults = UserDefaults.standard
        let appDomain = "local.frank.phonto.manager"
        let appPreferences = defaults.persistentDomain(forName: appDomain) as NSDictionary?
        let globalPreferences = defaults.persistentDomain(forName: UserDefaults.globalDomain) as NSDictionary?
        let language = AppLanguage.bootstrap()
        // An internal, read-only packaging check runs before AppStore or UI.
        if CommandLine.arguments.contains("--localization-probe") {
            let report: [String: Any] = [
                "language": language.rawValue,
                "main": Bundle.main.preferredLocalizations,
                "appkit": Bundle(identifier: "com.apple.AppKit")?.preferredLocalizations ?? [],
                "avkit": Bundle(identifier: "com.apple.AVKit")?.preferredLocalizations ?? [],
                "sample": L10n.text("app.cancel"),
                "persistent_preferences_unchanged":
                    appPreferences == defaults.persistentDomain(forName: appDomain) as NSDictionary? &&
                    globalPreferences == defaults.persistentDomain(forName: UserDefaults.globalDomain) as NSDictionary?,
                "permission": Bundle.main.localizedString(forKey: "NSRemovableVolumesUsageDescription", value: nil, table: "InfoPlist")
            ]
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]),
               let text = String(data: data, encoding: .utf8) { print(text) }
            return
        }
        // Packaging QA uses a temporary signed app opened by LaunchServices.
        // This probes the real parent/child handshake and cancels before any
        // wallpaper, preferences, or application removal can be requested.
        if CommandLine.arguments.contains("--uninstall-preflight-probe") {
            _ = NSApplication.shared
            Task { @MainActor in
                do {
                    let session = try await UninstallSession.prepare()
                    try await session.cancelAndWait()
                    print("{\"uninstall_preflight\":\"ready_and_cleaned\"}")
                } catch {
                    let value = ["uninstall_preflight": "failed", "detail": (error as? BackendFailure)?.message ?? error.localizedDescription]
                    if let data = try? JSONSerialization.data(withJSONObject: value), let json = String(data: data, encoding: .utf8) { print(json) }
                }
                fflush(stdout)
                NSApp.terminate(nil)
            }
            NSApp.run()
            return
        }
        if AutomationLocationProbeEntry.handle(CommandLine.arguments) { return }
        PhontoApp.main()
    }
}

struct PhontoApp: App {
    @NSApplicationDelegateAdaptor(PhontoAppDelegate.self) private var delegate
    @State private var store: AppStore
    @State private var automation: AutomationViewModel
    @Environment(\.openWindow) private var openWindow

    init() {
        let automation = AutomationViewModel()
        _automation = State(initialValue: automation)
        _store = State(initialValue: AppStore(preferences: .standard, resourceManualSelection: automation.manualSelection))
    }

    var body: some Scene {
        WindowGroup("Phonto Native", id: "library", for: String.self) { _ in
            ContentView(store: store, automation: automation)
                .environment(\.locale, AppLanguage.current.locale)
                .frame(minWidth: 860, minHeight: 580)
                .task(id: store.page) { await automation.observeVisibleLibrary(store) }
                .onAppear {
                    delegate.store = store
                    delegate.automation = automation
                    store.refresh()
                }
        } defaultValue: {
            "main"
        }
        .defaultSize(width: 1120, height: 760)
        .commands {
            CommandGroup(after: .appInfo) {
                Button(L10n.text("app.licenses_menu")) { openWindow(id: "licenses") }
                Divider()
                Button(L10n.text("automation.menu")) {
                    store.page = .automation
                    openWindow(id: "library", value: "main")
                }
                    .disabled(store.quitPending || store.maintenancePresented || store.isReordering)
                Button(L10n.text("resources.menu")) { store.openResourceMaintenance() }
                    .disabled(!store.canOpenResourceMaintenance || automation.hasPresentedEditor)
                Button(L10n.text("maintenance.menu")) { store.openMaintenance(uninstall: false) }.disabled(!store.canOpenMaintenance || automation.hasPresentedEditor)
                Button(L10n.text("maintenance.uninstall_menu")) { store.openMaintenance(uninstall: true) }
                    .disabled(!automation.canManageServices || !store.canOpenMaintenance || automation.hasPresentedEditor)
            }
            CommandGroup(replacing: .newItem) {
                Button(L10n.text("app.add_video")) { store.pickVideos() }
                    .keyboardShortcut("o", modifiers: .command)
                    .disabled(!store.canPrepareVideos || automation.hasPresentedEditor)
            }
            CommandGroup(after: .toolbar) {
                Button(L10n.text("app.reorder")) { store.beginReorder() }.disabled(!store.canBeginReorder || automation.hasPresentedEditor)
                Button(L10n.text("app.refresh")) { store.refresh() }.keyboardShortcut("r", modifiers: .command)
                Button(L10n.text("app.system_wallpaper")) { store.openSystemWallpaper() }
            }
        }
        Window(L10n.text("app.licenses_title"), id: "licenses") {
            LicenseView()
                .environment(\.locale, AppLanguage.current.locale)
        }
        .defaultSize(width: 760, height: 600)

    }
}

@MainActor
final class PhontoAppDelegate: NSObject, NSApplicationDelegate {
    private var pressure: DispatchSourceMemoryPressure?
    weak var store: AppStore?
    weak var automation: AutomationViewModel?
    var quitAlertResponse: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    func applicationDidFinishLaunching(_ notification: Notification) {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { Task { await LibraryThumbnailCache.shared.trimForMemoryPressure() } }
        source.activate()
        pressure = source
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    private var wasInactive = false
    func applicationDidResignActive(_ notification: Notification) { wasInactive = true }
    func applicationDidBecomeActive(_ notification: Notification) {
        defer { wasInactive = false }
        guard wasInactive, let store, store.page == .wallpapers, !store.isReordering,
              !store.editorPresented, store.previewItem == nil, !store.isPreparing,
              store.renameCandidate == nil, store.deleteCandidate == nil, store.adoptCandidate == nil else { return }
        // System Settings may have changed the selection while Phonto was away.
        store.refresh()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let store else { return .terminateNow }
        automation?.connectQuitLifecycle(to: store)
        if store.uninstallReadyToQuit { return .terminateNow }
        if store.maintenanceBusy { return .terminateCancel }
        if automation?.hasUnsavedChanges == true {
            let alert = NSAlert()
            alert.messageText = L10n.text("automation.quit_unsaved")
            alert.informativeText = L10n.text("automation.discard_description")
            alert.addButton(withTitle: L10n.text("automation.quit_discard"))
            alert.addButton(withTitle: L10n.text("automation.keep_editing"))
            guard quitAlertResponse(alert) == .alertFirstButtonReturn else { return .terminateCancel }
            automation?.dismissEditor()
        }
        if store.quitPending { return .terminateLater }
        if store.reorderDirty && !store.operationActive {
            let alert = NSAlert()
            alert.messageText = L10n.text("quit.unsaved")
            alert.informativeText = L10n.text("quit.unsaved_message")
            alert.addButton(withTitle: L10n.text("quit.save"))
            alert.addButton(withTitle: L10n.text("quit.discard"))
            alert.addButton(withTitle: L10n.text("app.cancel"))
            switch quitAlertResponse(alert) {
            case .alertFirstButtonReturn:
                guard store.canSaveReorder else { return .terminateCancel }
                if store.confirmReorder(quitAfterSaving: true) != nil { return .terminateLater }
                return finishOrDeferQuit(store)
            case .alertSecondButtonReturn:
                store.cancelReorder(resumeQueue: false)
                return finishOrDeferQuit(store)
            default: return .terminateCancel
            }
        }
        guard store.operationActive || automation?.busy == true || store.isAnalysisBusy || store.isPreparing || store.isReading else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = store.operationActive || automation?.busy == true ? L10n.text("quit.operation") : L10n.text("quit.analysis")
        alert.informativeText = L10n.text("quit.wait_message")
        alert.addButton(withTitle: L10n.text("quit.wait"))
        alert.addButton(withTitle: L10n.text("quit.stay"))
        if quitAlertResponse(alert) == .alertFirstButtonReturn { return finishOrDeferQuit(store) }
        return .terminateCancel
    }

    private func finishOrDeferQuit(_ store: AppStore) -> NSApplication.TerminateReply {
        guard store.operationActive || automation?.busy == true || store.isAnalysisBusy || store.isPreparing || store.isReading else { return .terminateNow }
        store.requestQuitAfterCurrent()
        return .terminateLater
    }
}
