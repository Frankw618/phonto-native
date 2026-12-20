import AppKit
import Foundation
import PhontoCore
import OSLog

@main
enum PhontoAutomationEntry {
    @MainActor static func main() {
        // Packaging can inspect the executable without initializing services,
        // opening the user's state, or registering anything with launchd.
        if CommandLine.arguments.contains("--self-check") {
            print("{\"automation_version\":1,\"selection_protocol_version\":1}")
            return
        }
        _ = AppLanguage.bootstrap()
        do {
            let app = try AutomationInstallation.executingAgentAppURL()
            let identity = try AutomationInstallation.inspectAppIdentity(appURL: app)
            if CommandLine.arguments.contains("--installation-probe") {
                let data = try JSONSerialization.data(withJSONObject: ["app_version": identity.version,
                    "app_build": identity.build, "source_sha256": identity.sourceSHA256], options: [.sortedKeys])
                print(String(decoding: data, as: UTF8.self))
                return
            }
            // A stale system association must never let a development or
            // rollback copy take over scheduling. Exit successfully so
            // failure-only KeepAlive does not repeatedly launch this copy.
            guard app.path == AutomationInstallation.installedPath else { return }
            _ = NSApplication.shared
            if let index = CommandLine.arguments.firstIndex(of: "--location-authorize") {
                guard !CommandLine.arguments.contains("--location-probe"),
                      CommandLine.arguments.indices.contains(index + 1),
                      let requestID = UUID(uuidString: CommandLine.arguments[index + 1]),
                      let launchDate = NSRunningApplication.current.launchDate else {
                    throw BackendFailure(code: "automation_blocked", message: "Launch a valid helper authorization request through Phonto.")
                }
                let provider = SystemAutomationLocationProvider()
                let presentation = AutomationLocationAuthorizationPresentation { provider.cancel() }
                let helper = AutomationLocationProducer(pid: ProcessInfo.processInfo.processIdentifier, launchDate: launchDate)
                let task = Task { @MainActor in
                    do {
                        try await AutomationLocationProbeService.runAuthorizationHelper(identity: identity, requestID: requestID,
                            helper: helper, helperBundleIdentifier: Bundle.main.bundleIdentifier ?? "", provider: provider,
                            activate: { try await presentation.activate() }, cancelActivation: { presentation.cancel() },
                            isCancellationRequested: { presentation.cancelled })
                    } catch {
                        Logger(subsystem: "local.frank.phonto.manager", category: "Automation")
                            .error("The explicit helper location authorization did not complete.")
                    }
                    presentation.finish()
                    NSApp.terminate(nil)
                }
                withExtendedLifetime((task, presentation)) { NSApp.run() }
                return
            }
            NSApp.setActivationPolicy(.prohibited)
            if CommandLine.arguments.contains("--location-probe") {
                let task = Task { @MainActor in
                    do {
                        try await AutomationLocationProbeService.runHelper(identity: identity, provider: SystemAutomationLocationProvider(),
                            helperBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
                    }
                    catch { Logger(subsystem: "local.frank.phonto.manager", category: "Automation").error("The isolated location probe did not complete.") }
                    NSApp.terminate(nil)
                }
                withExtendedLifetime(task) { NSApp.run() }
                return
            }
            guard try !AutomationLocationProbeService(appURL: app).hasRetainedState() else {
                throw BackendFailure(code: "automation_blocked", message: "Finish the retained location authorization/probe session before starting automation.")
            }
            let runtime = try AutomationAgentRuntime(identity: identity, directory: AutomationStore.defaultDirectory)
            try runtime.start()
            withExtendedLifetime(runtime) { NSApp.run() }
        } catch {
            Logger(subsystem: "local.frank.phonto.manager", category: "Automation")
                .error("Automation startup failed: \(error.localizedDescription, privacy: .private)")
            fputs("Phonto automation did not start: \(error.localizedDescription)\n", stderr)
        }
    }
}
