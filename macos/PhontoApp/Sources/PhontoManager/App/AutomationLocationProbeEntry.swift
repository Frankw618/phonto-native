import AppKit
import Darwin
import Foundation
import PhontoCore

/// Explicit developer-only diagnostics. Invoke the request through LaunchServices
/// after user approval; these paths never create AppStore or a wallpaper backend.
@MainActor enum AutomationLocationProbeEntry {
    static func handle(_ arguments: [String]) -> Bool {
        let request = arguments.contains("--location-probe-request")
        let report = arguments.contains("--location-probe-report")
        let cleanup = arguments.contains("--location-probe-cleanup")
        guard request || report || cleanup else { return false }
        _ = NSApplication.shared
        if request { NSApp.setActivationPolicy(.regular); NSApp.activate(ignoringOtherApps: true) }
        else { NSApp.setActivationPolicy(.prohibited) }
        Task { @MainActor in
            let service = AutomationLocationProbeService()
            do {
                if request {
                    guard let launched = NSRunningApplication.current.launchDate else {
                        throw BackendFailure(code: "automation_blocked", message: "Launch the explicit location probe through LaunchServices.")
                    }
                    let result = try await service.authorizeHelper(managerPID: getpid(), managerLaunchDate: launched)
                    if result.authorization == AutomationLocationAuthorization.authorized.rawValue, result.usableFix {
                        let id = try service.prepareAuthorizedProbe(requestID: result.requestID)
                        try await service.ensureProbeStarted(requestID: id)
                        output(["phase": "helper_authorization", "authorization": result.authorization,
                                "usable_fix": result.usableFix, "helper_pid": result.helper.pid,
                                "helper_bundle_identifier": result.helperBundleIdentifier,
                                "request_started_at_unix_ms": result.requestStartedAt.timeIntervalSince1970 * 1000,
                                "sample_at_unix_ms": result.sampleAt.map { $0.timeIntervalSince1970 * 1000 } ?? NSNull(),
                                "completed_at_unix_ms": result.completedAt.timeIntervalSince1970 * 1000,
                                "request_id": id.uuidString, "probe_registered": true,
                                "probe_started": true])
                    } else {
                        output(["phase": "helper_authorization", "authorization": result.authorization,
                                "usable_fix": false, "probe_registered": false,
                                "reason": result.reason ?? "authorization_incomplete"])
                    }
                } else if cleanup {
                    try await service.unregisterAndClean()
                    output(["phase": "cleanup", "status": "unregistered"])
                } else if let result = try service.readResult() {
                    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                    encoder.dateEncodingStrategy = .millisecondsSince1970
                    print(String(decoding: try encoder.encode(result), as: UTF8.self))
                } else if let result = try service.readAuthorizationResult() {
                    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                    encoder.dateEncodingStrategy = .millisecondsSince1970
                    print(String(decoding: try encoder.encode(result), as: UTF8.self))
                } else {
                    output(["phase": "background", "status": "pending_or_not_requested"])
                }
            } catch {
                var failure: [String: Any] = ["phase": "probe", "status": "failed", "detail": error.localizedDescription]
                if request {
                    failure["registration_state"] = service.status.rawValue
                    failure["startup_verified"] = false
                }
                output(failure)
            }
            fflush(stdout)
            NSApp.terminate(nil)
        }
        NSApp.run()
        return true
    }

    private static func output(_ value: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) {
            print(String(decoding: data, as: UTF8.self))
        }
    }
}
