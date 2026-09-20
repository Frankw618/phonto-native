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
        PhontoApp.main()
    }
}

struct PhontoApp: App {
    @NSApplicationDelegateAdaptor(PhontoAppDelegate.self) private var delegate
    @State private var store = AppStore()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        WindowGroup("Phonto Native", id: "library") {
            ContentView(store: store)
                .environment(\.locale, AppLanguage.current.locale)
                .frame(minWidth: 860, minHeight: 580)
                .onAppear {
                    delegate.store = store
                    store.refresh()
                }
        }
        .defaultSize(width: 1120, height: 760)
        .commands {
            CommandGroup(after: .appInfo) {
                Button(L10n.text("app.licenses_menu")) { openWindow(id: "licenses") }
                Divider()
                Button(L10n.text("maintenance.menu")) { store.openMaintenance(uninstall: false) }.disabled(!store.canOpenMaintenance)
                Button(L10n.text("maintenance.uninstall_menu")) { store.openMaintenance(uninstall: true) }.disabled(!store.canOpenMaintenance)
            }
            CommandGroup(replacing: .newItem) {
                Button(L10n.text("app.add_video")) { store.pickVideos() }
                    .keyboardShortcut("o", modifiers: .command)
                    .disabled(!store.canPrepareVideos)
            }
            CommandGroup(after: .toolbar) {
                Button(L10n.text("app.reorder")) { store.beginReorder() }.disabled(!store.canBeginReorder)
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
    weak var store: AppStore?
    var quitAlertResponse: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let store else { return .terminateNow }
        if store.uninstallReadyToQuit { return .terminateNow }
        if store.maintenanceBusy { return .terminateCancel }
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
        guard store.operationActive || store.isAnalysisBusy || store.isPreparing || store.isReading else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = store.operationActive ? L10n.text("quit.operation") : L10n.text("quit.analysis")
        alert.informativeText = L10n.text("quit.wait_message")
        alert.addButton(withTitle: L10n.text("quit.wait"))
        alert.addButton(withTitle: L10n.text("quit.stay"))
        if quitAlertResponse(alert) == .alertFirstButtonReturn { return finishOrDeferQuit(store) }
        return .terminateCancel
    }

    private func finishOrDeferQuit(_ store: AppStore) -> NSApplication.TerminateReply {
        guard store.operationActive || store.isAnalysisBusy || store.isPreparing || store.isReading else { return .terminateNow }
        store.requestQuitAfterCurrent()
        return .terminateLater
    }
}
