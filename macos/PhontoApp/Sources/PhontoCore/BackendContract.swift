import Foundation

/// Wire v1 stays extensible; command-specific required fields are checked here.
public enum BackendCommand: String, Sendable, CaseIterable {
    case list, probe, install, remove, rename, reorder, restore, diagnose, check, cleanup, uninstall, adopt, activate, resources
    case loopAnalysis = "loop_analysis"
    case finalizeUninstall = "finalize_uninstall"
    case catalogUpgrade = "catalog_upgrade"

    public func validateRequest(_ arguments: [String]) throws {
        guard arguments.first == executableArgument else {
            throw BackendFailure(code: "protocol_error", message: "The wallpaper command does not match the request arguments; no operation was started.")
        }
    }

    public var executableArgument: String {
        switch self {
        case .list: "list-lockscreen-wallpapers"
        case .probe: "probe-lockscreen-video"
        case .install: "install-live-lockscreen"
        case .remove: "remove-lockscreen-wallpaper"
        case .rename: "rename-lockscreen-wallpaper"
        case .reorder: "reorder-lockscreen-wallpapers"
        case .restore: "restore-lockscreen-backup"
        case .diagnose: "diagnose-lockscreen-video"
        case .loopAnalysis: "analyze-lockscreen-loop"
        case .check: "check-lockscreen-video"
        case .cleanup: "cleanup-lockscreen-backups"
        case .uninstall: "uninstall-lockscreen-wallpapers"
        case .finalizeUninstall: "finalize-uninstall-state"
        case .adopt: "adopt-lockscreen-ownership"
        case .activate: "activate-lockscreen-wallpaper"
        case .resources: "maintain-lockscreen-resources"
        case .catalogUpgrade: "upgrade-lockscreen-catalog"
        }
    }
}

/// This only distinguishes the boolean option from its spelling inside values;
/// Rust/Clap remains responsible for parsing and validating the full request.
private func requestHasDryRun(_ arguments: [String]) -> Bool {
    let valueOptions: Set<String> = ["--name", "--start", "--end", "--speed", "--if-exists", "--plan-token",
                                     "--super-resolution", "--quality", "--interpolate-fps", "--source-token", "--expected-variant", "--preview-id"]
    var index = 1
    while index < arguments.count {
        let argument = arguments[index]
        if argument == "--" { return false }
        if valueOptions.contains(argument) { index += 2; continue }
        if argument == "--dry-run" { return true }
        index += 1
    }
    return false
}

public extension BackendEvent {
    @discardableResult func validated(for expected: BackendCommand, arguments: [String] = []) throws -> BackendEvent {
        func require(_ condition: Bool) throws {
            if !condition { throw BackendFailure(code: "protocol_error", message: "The helper response for \(expected.rawValue) is missing valid fields.") }
        }
        func present(_ value: String?) -> Bool { value?.isEmpty == false }
        try require(version == 1 && type == "result" && command == expected.rawValue)
        let dryRun = requestHasDryRun(arguments)
        if let reloadWarning {
            try require(!dryRun && !reloadWarning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                        !["unchanged", "planned", "skipped"].contains(status ?? ""))
        }
        switch expected {
        case .list:
            try require(items != nil && present(backendState))
            if let items {
                try require(items.allSatisfy { !$0.id.isEmpty } && Set(items.map(\.id)).count == items.count)
                for item in items {
                    if item.canRepair {
                        try require(item.protectionState == "protected" && item.resourceState == "missing" && !item.ownershipChanged)
                    }
                    if let storage = item.storage {
                        try require(storage.reclaimableBytes <= storage.totalBytes)
                        try require(item.resourceState != "unsafe" && present(item.videoPath) && present(item.thumbnailPath))
                    }
                }
            }
            if backendState == "recovery_required" { try require(present(backupID)) }
            if capabilities?.catalogUpgradeV1 == true { try require(catalogCompatibility != nil) }
            if catalogCompatibility?.canUpgrade == true { try require(capabilities?.catalogUpgradeV1 == true) }
        case .probe:
            if let sourceToken { try require(UUID(uuidString: sourceToken) != nil) }
            if let outputFps { try require(outputFps.isFinite && outputFps > 0) }
            if let resolutionSupport {
                try require(resolutionSupport.isValid && sourceToken != nil && output?.isValid == true)
                try require([encodedWidth, encodedHeight].allSatisfy { $0.map { $0.isFinite && $0 > 0 && $0 <= Double(Int32.max) } == true })
            }
            if let output { try require(output.isValid) }
            try require(durationSeconds.map { $0.isFinite && $0 > 0 } == true)
            try require(trackStartSeconds?.isFinite == true)
            try require(displayWidth.map { $0.isFinite && $0 > 0 } == true && displayHeight.map { $0.isFinite && $0 > 0 } == true)
            try require(present(inputPath) && present(sourceID) && present(variantID) && exists != nil)
        case .install:
            let statuses = dryRun ? ["planned", "skipped"] : ["imported", "updated", "skipped"]
            try require(statuses.contains(status ?? "") && present(assetID))
        case .remove, .rename:
            let statuses: [String]
            if dryRun {
                if expected == .remove { statuses = ["planned"] }
                else { statuses = ["planned", "unchanged"] }
            } else if expected == .remove {
                statuses = ["removed"]
            } else {
                statuses = ["renamed", "unchanged"]
            }
            try require(statuses.contains(status ?? "") && present(assetID))
            if arguments.count > 1 { try require(assetID == arguments[1]) }
        case .reorder:
            try require((dryRun ? ["planned", "unchanged"] : ["reordered", "unchanged"]).contains(status ?? ""))
        case .activate:
            try require((dryRun ? ["planned", "unchanged"] : ["activated", "unchanged"]).contains(status ?? ""))
            try require(present(assetID) && activationScope == "all_displays_and_spaces")
            try require(activationSlots == ["desktop", "screen_saver"] && changedNodes != nil)
            if arguments.count > 1 { try require(assetID == arguments[1]) }
            if status == "unchanged" { try require(changedNodes == 0 && reloadWarning == nil) }
            else { try require(changedNodes.map { $0 > 0 } == true) }
            if status != "activated" { try require(reloadWarning == nil) }
        case .restore:
            let target = dryRun ? backupID : restoredID ?? backupID
            try require(status == (dryRun ? "planned" : "restored") && present(target))
            if arguments.count > 1 { try require(target == arguments[1]) }
        case .adopt:
            // A preview carries the token its confirmation must echo; an applied
            // adoption never carries one, so a stale preview cannot pass as done.
            try require(status == (dryRun ? "planned" : "adopted") && present(assetID))
            try require(present(planToken) == dryRun && ownershipCurrent != nil && changed != nil)
            if arguments.count > 1 { try require(assetID == arguments[1]) }
        case .catalogUpgrade:
            try require((dryRun ? ["planned", "unchanged"] : ["upgraded", "unchanged"]).contains(status ?? ""))
            try require(catalogUpgradeReport != nil)
            if let report = catalogUpgradeReport {
                if status == "planned" { try require(report.changesRequired) }
                if status == "upgraded" { try require(report.changesRequired && present(backupID)) }
                if status == "unchanged" { try require(!report.changesRequired && backupID == nil) }
                if dryRun { try require(backupID == nil) }
            }
            if let reloadWarning {
                try require(status == "upgraded" && !reloadWarning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        case .resources:
            try require((dryRun ? ["planned"] : ["completed", "unchanged", "partial"]).contains(status ?? ""))
            try require(resourceReport != nil)
            if let report = resourceReport {
                if let reloadWarning {
                    try require(!reloadWarning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    try require(!dryRun && status != "unchanged" && report.repairCount > 0)
                }
                if dryRun {
                    try require(report.completedCount == 0 && report.failure == nil)
                } else {
                    try require(report.blockedCount == 0)
                    switch status {
                    case "completed": try require(report.completedCount == report.protectCount + report.repairCount && report.failure == nil)
                    case "unchanged": try require(!report.hasChanges && report.completedCount == 0 && report.failure == nil)
                    case "partial": try require(report.completedCount > 0 && present(report.failure))
                    default: try require(false)
                    }
                }
                let scope = arguments.dropFirst().prefix { !$0.hasPrefix("--") }
                if !scope.isEmpty { try require(Set(scope) == Set(report.items.map(\.id))) }
            }
        case .cleanup, .uninstall, .finalizeUninstall:
            let statuses: [String]
            if dryRun {
                statuses = ["planned"]
            } else if expected == .cleanup {
                statuses = ["cleaned", "partial"]
            } else if expected == .finalizeUninstall {
                statuses = ["finalized", "partial"]
            } else {
                statuses = ["uninstalled", "restored", "partial"]
            }
            try require(statuses.contains(status ?? ""))
            try require(report != nil)
            try require(report?.planToken.isEmpty == false)
        case .diagnose:
            try require(present(inputPath) && frames.map { $0 > 0 } == true)
        case .loopAnalysis:
            try require(present(inputPath) && durationSeconds.map { $0.isFinite && $0 > 0 } == true)
            try require(nominalFps.map { $0.isFinite && $0 > 0 } == true && frames.map { $0 >= 0 } == true)
            guard let candidates else { try require(false); break }
            try require(candidates.count <= 3 && Set(candidates.map(\.id)).count == candidates.count)
            try require(candidates.allSatisfy { $0.isValid(duration: durationSeconds ?? 0) })
            try require(candidates.isEmpty ? ["static", "no_match"].contains(reason ?? "") : reason == nil)
        case .check:
            if let index = arguments.firstIndex(of: "--preview-id") {
                try require(arguments.indices.contains(index + 1) && previewID == arguments[index + 1] &&
                    previewID.flatMap(UUID.init(uuidString:)) != nil &&
                    previewID != "00000000-0000-0000-0000-000000000000" && output != nil &&
                    outputDurationSeconds.map { $0.isFinite && $0 > 0 && $0 <= 5.1 } == true)
                guard let times = previewTimes, let duration = outputDurationSeconds else { try require(false); break }
                try require(times.count == frames && times.count <= 4096 &&
                    times.allSatisfy { $0.isFinite && $0 >= 0 && $0 < duration } && zip(times, times.dropFirst()).allSatisfy(<))
            } else { try require(previewID == nil && previewTimes == nil) }
            if let output { try require(output.isValid) }
            try require(status == "compatible" && present(inputPath) && frames.map { $0 > 0 } == true)
        }
        return self
    }
}

public extension WallpaperBackend {
    /// Compatibility entry point; string and typed commands share one contract.
    func run(_ arguments: [String], expectedCommand: String,
             progress: @escaping @Sendable (BackendEvent) async -> Void = { _ in }) async throws -> BackendEvent {
        guard let command = BackendCommand(rawValue: expectedCommand) else {
            throw BackendFailure(code: "protocol_error", message: "Unknown wallpaper command.")
        }
        return try await run(arguments, command: command, progress: progress)
    }

    func run(_ arguments: [String], command: BackendCommand,
             progress: @escaping @Sendable (BackendEvent) async -> Void = { _ in }) async throws -> BackendEvent {
        try command.validateRequest(arguments)
        let event = try await performRequest(arguments, expectedCommand: command.rawValue, progress: progress)
        return try event.validated(for: command, arguments: arguments)
    }
}

public extension WallpaperBackend {
    /// Retry only read admission, never an operation that may have committed.
    @MainActor
    func listAfterWriter(stopping: @MainActor () -> Bool = { false }) async throws -> BackendEvent {
        for delay in [50, 100, 200, 400, 800, 1000] {
            do { return try await run(BackendArguments.list, command: .list) }
            catch let issue as BackendFailure where issue.code == "busy" && !stopping() {
                try await Task.sleep(for: .milliseconds(delay))
            }
        }
        return try await run(BackendArguments.list, command: .list)
    }
}
