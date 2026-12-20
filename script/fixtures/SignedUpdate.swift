// A standalone launch-only fixture. Neither role links PhontoCore or opens
// the user's rules, location, preferences, wallpaper library or backend.
import Darwin
import Foundation
import ServiceManagement

@main
struct SignedUpdate {
    #if BUILD70
    static let build = "70"
    #elseif BUILD71
    static let build = "71"
    #elseif BUILD72
    static let build = "72"
    #else
    #error("Choose an update fixture build")
    #endif

    static func main() async {
        let bundle = Bundle.main
        let helper = bundle.executableURL?.lastPathComponent == "UpdateAgent"
        let path = bundle.bundleURL.resolvingSymlinksInPath()
        let parent = helper ? path.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent() : path
        let root = parent.deletingLastPathComponent()
        let identifier = "local.frank.phonto.updatefixture." + root.lastPathComponent
        let label = identifier + ".agent"
        guard root.lastPathComponent.hasPrefix("PhontoProbe-"),
              root.deletingLastPathComponent().path == FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications").path,
              parent.lastPathComponent == "UpdateFixture.app",
              bundle.bundleIdentifier == (helper ? label : identifier),
              bundle.infoDictionary?["CFBundleVersion"] as? String == build else { return }

        func publish(_ name: String, _ value: String) throws {
            try Data(value.utf8).write(to: root.appendingPathComponent("\(name)-\(build)"), options: .atomic)
        }
        if helper {
            guard path.path == parent.path + "/Contents/Helpers/UpdateAgent.app",
                  ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == label else { return }
            // A build-specific receipt, validated against the live launchd PID,
            // distinguishes real execution from registration or a stale binary.
            try? publish("ready", String(getpid()))
            let stop = root.appendingPathComponent("stop-" + build)
            let deadline = ContinuousClock.now.advanced(by: .seconds(60))
            while !FileManager.default.fileExists(atPath: stop.path), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            return
        }

        let args = CommandLine.arguments
        guard args.count == 2, ["start", "unregister"].contains(args[1]) else { return }
        let service = SMAppService.agent(plistName: label + ".plist")
        let action = args[1]
        do {
            if action == "start" {
                guard service.status == .notRegistered || service.status == .notFound else {
                    try publish(action, "Unexpected existing status \(service.status.rawValue)")
                    return
                }
                try service.register()
                try publish(action, service.status == .enabled ? "enabled" : "Status \(service.status.rawValue)")
            } else {
                if service.status != .notRegistered { try await service.unregister() }
                try publish(action, service.status == .notRegistered ? "absent" : "Status \(service.status.rawValue)")
            }
        } catch {
            let failure = error as NSError
            try? publish(action, "\(failure.domain) \(failure.code)")
        }
    }
}
