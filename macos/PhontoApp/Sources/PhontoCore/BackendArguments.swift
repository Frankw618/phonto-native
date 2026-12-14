import Foundation

public enum BackendArguments {
    public static func upgradeCatalog(dryRun: Bool, planToken: String? = nil) -> [String] {
        [BackendCommand.catalogUpgrade.executableArgument] + (dryRun ? ["--dry-run"] : []) +
            (planToken.map { ["--plan-token", $0] } ?? []) + ["--json"]
    }
    public static func maintainResources(ids: [String] = [], dryRun: Bool, planToken: String? = nil) -> [String] {
        [BackendCommand.resources.executableArgument] + ids + (dryRun ? ["--dry-run"] : []) +
            (planToken.map { ["--plan-token", $0] } ?? []) + ["--json"]
    }
    public static func maintenance(uninstall: Bool, dryRun: Bool, planToken: String? = nil, recover: Bool = false) -> [String] {
        [(uninstall ? BackendCommand.uninstall : .cleanup).executableArgument] + (recover ? ["--recover"] : []) + (dryRun ? ["--dry-run"] : []) + (planToken.map { ["--plan-token", $0] } ?? []) + ["--json"]
    }
    public static func finalizeUninstall(dryRun: Bool, planToken: String? = nil) -> [String] {
        [BackendCommand.finalizeUninstall.executableArgument] + (dryRun ? ["--dry-run"] : []) + (planToken.map { ["--plan-token", $0] } ?? []) + ["--json"]
    }
    public static let list = [BackendCommand.list.executableArgument, "--json"]
    public static func number(_ value: Double) -> String {
        // Preserve the probe's exact Double, including fractional frame durations.
        // Decimal UI formatting must never round an end time past the actual track.
        String(value)
    }
    public static func probe(_ url: URL, edit: ClipEdit? = nil, endIsFullLength: Bool = false,
                             processing: VideoProcessingOptions = .init()) -> [String] {
        var args = [BackendCommand.probe.executableArgument, url.path]
        if let edit { args += editArguments(edit, omitEnd: endIsFullLength) }
        return args + processing.arguments + ["--json"]
    }
    public static func comparison(_ request: ComparisonRequest, ticket: UUID) -> [String] {
        [BackendCommand.check.executableArgument, request.url.path] + editArguments(request.edit) +
            request.options.arguments + ["--preview-id", ticket.uuidString.lowercased(),
                                         "--source-token", request.sourceToken, "--json"]
    }
    public static func diagnose(_ url: URL) -> [String] {
        [BackendCommand.diagnose.executableArgument, url.path, "--json"]
    }
    public static func analyzeLoop(_ url: URL, edit: ClipEdit, interpolateFps: Int?) -> [String] {
        [BackendCommand.loopAnalysis.executableArgument, url.path] + editArguments(edit) +
        VideoProcessingOptions(interpolateFps: interpolateFps).cadenceArguments +
        ["--min-seconds", "2", "--max-seconds", number(min(LoopCandidate.longestSearchSeconds, edit.end - edit.start)), "--json"]
    }
    public static func install(_ draft: VideoDraft, expectedVariant: String? = nil) -> [String] {
        var args = [BackendCommand.install.executableArgument, draft.url.path]
        if !draft.isUnedited { args += editArguments(draft.edit, omitEnd: draft.edit.end == draft.duration) }
        args += draft.processing.arguments
        if let expectedVariant { args += ["--expected-variant", expectedVariant] }
        if let token = draft.sourceToken { args += ["--source-token", token] }
        return args + ["--name", draft.displayName, "--if-exists", "skip", "--json"]
    }
    public static func remove(id: String, dryRun: Bool = false, keepUndo: Bool = false) -> [String] {
        [BackendCommand.remove.executableArgument, id] + (dryRun ? ["--dry-run"] : keepUndo ? ["--keep-undo"] : []) + ["--json"]
    }
    public static func activate(id: String, dryRun: Bool = false) -> [String] {
        [BackendCommand.activate.executableArgument, id] + (dryRun ? ["--dry-run"] : []) + ["--json"]
    }
    public static func rename(id: String, name: String) -> [String] {
        [BackendCommand.rename.executableArgument, id, "--name", name, "--json"]
    }
    public static func reorder(ids: [String], dryRun: Bool = false) -> [String] {
        [BackendCommand.reorder.executableArgument] + ids + (dryRun ? ["--dry-run"] : []) + ["--json"]
    }
    public static func restore(id: String, dryRun: Bool) -> [String] {
        [BackendCommand.restore.executableArgument, id] + (dryRun ? ["--dry-run"] : []) + ["--json"]
    }
    public static func adoptOwnership(id: String, dryRun: Bool, planToken: String? = nil) -> [String] {
        [BackendCommand.adopt.executableArgument, id] + (dryRun ? ["--dry-run"] : []) + (planToken.map { ["--plan-token", $0] } ?? []) + ["--json"]
    }
    private static func editArguments(_ edit: ClipEdit, omitEnd: Bool = false) -> [String] {
        ["--start", number(edit.start)] + (omitEnd ? [] : ["--end", number(edit.end)]) + ["--speed", number(edit.speed)]
    }
}
