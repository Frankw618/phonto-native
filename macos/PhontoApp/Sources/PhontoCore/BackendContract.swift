import Foundation

/// Wire v1 stays extensible; command-specific required fields are checked here.
public enum BackendCommand: String, Sendable, CaseIterable {
    case list, probe, install, remove, rename, reorder, restore, diagnose, check, cleanup, uninstall, adopt
    case loopAnalysis = "loop_analysis"
    case finalizeUninstall = "finalize_uninstall"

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
        }
    }
}

/// This only distinguishes the boolean option from its spelling inside values;
/// Rust/Clap remains responsible for parsing and validating the full request.
private func requestHasDryRun(_ arguments: [String]) -> Bool {
    let valueOptions: Set<String> = ["--name", "--start", "--end", "--speed", "--if-exists", "--plan-token"]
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
        switch expected {
        case .list:
            try require(items != nil && present(backendState))
            if let items {
                try require(items.allSatisfy { !$0.id.isEmpty } && Set(items.map(\.id)).count == items.count)
                for item in items {
                    if let storage = item.storage {
                        try require(storage.reclaimableBytes <= storage.totalBytes)
                        try require(item.resourceState != "unsafe" && present(item.videoPath) && present(item.thumbnailPath))
                    }
                }
            }
            if backendState == "recovery_required" { try require(present(backupID)) }
        case .probe:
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
            try require(status == "compatible" && present(inputPath) && frames.map { $0 > 0 } == true)
        }
        return self
    }
}

public extension WallpaperBackend {
    func run(_ arguments: [String], command: BackendCommand,
             progress: @escaping @Sendable (BackendEvent) async -> Void = { _ in }) async throws -> BackendEvent {
        try command.validateRequest(arguments)
        let event = try await run(arguments, expectedCommand: command.rawValue, progress: progress)
        return try event.validated(for: command, arguments: arguments)
    }
}
