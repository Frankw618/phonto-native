import AppKit
import Foundation
import PhontoCore
import Darwin

enum FinalizationPhase: String, Codable { case prepared, finalizing, finalized }

struct ResumeState: Codable {
    let ticket: UninstallTicket
    let scratch: UninstallTreeSnapshot
    var runtime: [UninstallTreeSnapshot]?
    var phase: FinalizationPhase = .prepared
    var appRemovalStarted = false
    var dialogText: [String: String] = [:]
    var handoffCommitted = false

    init(ticket: UninstallTicket, scratch: UninstallTreeSnapshot, runtime: [UninstallTreeSnapshot]?) {
        self.ticket = ticket; self.scratch = scratch; self.runtime = runtime
    }

    private enum CodingKeys: String, CodingKey {
        case ticket, scratch, runtime, phase, appRemovalStarted, dialogText, handoffCommitted
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        ticket = try values.decode(UninstallTicket.self, forKey: .ticket)
        scratch = try values.decode(UninstallTreeSnapshot.self, forKey: .scratch)
        runtime = try values.decodeIfPresent([UninstallTreeSnapshot].self, forKey: .runtime)
        phase = try values.decodeIfPresent(FinalizationPhase.self, forKey: .phase) ?? .prepared
        appRemovalStarted = try values.decodeIfPresent(Bool.self, forKey: .appRemovalStarted) ?? false
        dialogText = try values.decodeIfPresent([String: String].self, forKey: .dialogText) ?? [:]
        // Historical phase flags never substitute for the explicit handoff.
        handoffCommitted = try values.decodeIfPresent(Bool.self, forKey: .handoffCommitted) ?? false
    }
}

@main
enum PhontoUninstaller {
    @MainActor private static var text: [String: String] = [:]
    @MainActor static func main() async {
        if CommandLine.arguments.dropFirst() == ["--self-check"] {
            print("PhontoUninstaller protocol 1")
            return
        }
        let continuationApp = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let scratch = continuationApp.deletingLastPathComponent()
        let temporaryRoot = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        guard continuationApp.lastPathComponent == "Phonto Uninstaller.app",
              scratch.deletingLastPathComponent().path == temporaryRoot.path,
              scratch.lastPathComponent.hasPrefix("phonto-uninstall-") else { return }
        let resumeURL = scratch.appendingPathComponent("resume.json")
        let state: ResumeState?
        if CommandLine.arguments.dropFirst() == ["--handshake"] {
            // A rejected handshake never grants cleanup authority. The manager
            // receives EOF and reports failed preflight before its write phase.
            do { state = try await prepareHandshake(continuationApp, scratch: scratch, resumeURL: resumeURL) }
            catch { return }
        } else if CommandLine.arguments.count == 1 {
            state = await retrying(operation: {
                try loadContinuation(scratch: scratch, resumeURL: resumeURL, continuationApp: continuationApp)
            }, onFailure: { showFailure($0, continuation: continuationApp) })
        } else { return }
        guard let state else { return }
        configureLanguage(state.ticket.language, savedText: state.dialogText)
        await routeContinuation(state, uninstall: {
            await continueUninstall($0, scratch: scratch, resumeURL: resumeURL, continuationApp: continuationApp)
        }, temporaryCleanup: { state in
            _ = await retrying(operation: {
                try finishTemporaryCleanup(state, scratch: scratch, resumeURL: resumeURL,
                                           clearRuntime: clearOwnRuntime, presentFinish: showTemporaryFinish)
            }, onFailure: { showFailure($0, continuation: continuationApp) })
        })
    }

    @MainActor private static func prepareHandshake(_ continuationApp: URL, scratch: URL, resumeURL: URL) async throws -> ResumeState? {
        var trusted: ResumeState?
        do {
            try requirePrivateScratch(scratch)
            try UninstallFiles.verifyCode(continuationApp)
            try UninstallFiles.verifyCode(scratch.appendingPathComponent("phonto"))
            guard let line = readLine(), line.utf8.count < 2_000_000 else { return nil }
            let ticket = try JSONDecoder().decode(UninstallTicket.self, from: Data(line.utf8))
            try UninstallFiles.require(ticket.version == 1 && ticket.parentPID == getppid(), "The uninstall request has an invalid parent.")
            guard let parent = NSRunningApplication(processIdentifier: ticket.parentPID),
                  parent.launchDate == ticket.parentLaunchDate,
                  parent.bundleIdentifier == UninstallFiles.bundleID,
                  parent.bundleURL?.resolvingSymlinksInPath().path == ticket.app.path else { return nil }
            try UninstallFiles.require(try UninstallFiles.snapshot(URL(fileURLWithPath: ticket.app.path)) == ticket.app,
                                       "The reviewed application has changed.")
            try UninstallFiles.preflightRuntime(home: FileManager.default.homeDirectoryForCurrentUser)
            try UninstallFiles.preflightRuntime(home: FileManager.default.homeDirectoryForCurrentUser, helper: true)
            var state = ResumeState(ticket: ticket, scratch: try UninstallFiles.captureTree(scratch), runtime: nil)
            trusted = state
            configureLanguage(ticket.language)
            state.dialogText = text
            trusted = state
            try save(state, at: resumeURL)
            print("ready"); fflush(stdout)
            guard readLine() == "commit" else {
                await cancelPreparedHandshake(state, scratch: scratch, resumeURL: resumeURL, clearRuntime: clearOwnRuntime,
                                              onFailure: { showFailure($0, continuation: continuationApp) })
                return nil
            }
            // Do not clear manager preferences, remove its app, or invoke the
            // finalization core until this explicit authorization is durable.
            guard let committed = await retrying(operation: {
                try commitHandoff(state, at: resumeURL)
            }, onFailure: { showFailure($0, continuation: continuationApp) }) else { return nil }
            state = committed
            // Keep the process instance, not its reusable PID. Cancellation must
            // not skip this barrier or authorize removal while the manager lives.
            while !parent.isTerminated {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { continuation.resume() }
                }
            }
            return state
        } catch {
            if let trusted {
                await cancelPreparedHandshake(trusted, scratch: scratch, resumeURL: resumeURL, clearRuntime: clearOwnRuntime,
                                              onFailure: { showFailure($0, continuation: continuationApp) })
            }
            throw error
        }
    }

    static func loadContinuation(scratch: URL, resumeURL: URL, continuationApp: URL,
                                 verifyCode: (URL) throws -> Void = UninstallFiles.verifyCode) throws -> ResumeState {
        let state = try JSONDecoder().decode(ResumeState.self, from: readResume(resumeURL))
        try validateContinuation(state, scratch: scratch)
        // Temporary-only cleanup never executes the copied core. It remains
        // available when an interrupted cancellation already removed that file.
        if state.handoffCommitted && state.phase != .finalized {
            try verifyCode(continuationApp)
            try verifyCode(scratch.appendingPathComponent("phonto"))
        }
        return state
    }

    static func commitHandoff(_ state: ResumeState, at url: URL) throws -> ResumeState {
        var committed = state
        committed.handoffCommitted = true
        try save(committed, at: url)
        return committed
    }

    @MainActor static func routeContinuation(_ state: ResumeState,
                                             uninstall: (ResumeState) async -> Void,
                                             temporaryCleanup: (ResumeState) async -> Void) async {
        if state.handoffCommitted { await uninstall(state) }
        else { await temporaryCleanup(state) }
    }

    @MainActor static func cancelPreparedHandshake(_ state: ResumeState, scratch: URL, resumeURL: URL,
                                                   clearRuntime: () throws -> Void, onFailure: (Error) -> Bool) async {
        var presentedFailure = false
        _ = await retrying(operation: {
            try UninstallFiles.require(!state.handoffCommitted, "A committed handoff cannot be cancelled as temporary preparation.")
            _ = try inspectScratch(state, scratch: scratch, resumeURL: resumeURL)
            // Normal EOF does not create AppKit or touch preferences. If a
            // failure dialog was needed, remove only its helper runtime state.
            if presentedFailure { try clearRuntime() }
            try cleanupScratch(state, scratch: scratch, resumeURL: resumeURL)
        }, onFailure: { error in
            presentedFailure = true
            return onFailure(error)
        })
    }

    /// Every retry reruns the failed read/validation or cleanup operation; an
    /// untrusted continuation is never passed to a destructive fallback.
    @MainActor static func retrying<Value>(operation: @MainActor () async throws -> Value,
                                          onFailure: @MainActor (Error) -> Bool) async -> Value? {
        while true {
            do { return try await operation() }
            catch { if !onFailure(error) { return nil } }
        }
    }

    @MainActor private static func continueUninstall(_ initial: ResumeState, scratch: URL, resumeURL: URL, continuationApp: URL) async {
        guard initial.handoffCommitted else { return }
        var state = initial
        let client = BackendClient(executable: scratch.appendingPathComponent("phonto"))
        var finalized = state.phase == .finalized
        while true {
            do {
                var current = state
                if finalized {
                    try finishCleanup(current, scratch: scratch, resumeURL: resumeURL,
                                      clearRuntime: clearOwnRuntime, presentFinish: showFinish)
                    return
                }
                try validateContinuation(current, scratch: scratch)
                try UninstallFiles.require(NSRunningApplication.runningApplications(withBundleIdentifier: UninstallFiles.bundleID).isEmpty,
                                           "Another Phonto application is running. Quit it, then retry.")
                let plan = try await client.run(BackendArguments.finalizeUninstall(dryRun: true), command: .finalizeUninstall)
                guard let report = plan.report, report.blockers.isEmpty else {
                    throw BackendFailure(code: "uninstall_blocked", message: plan.report?.blockers.joined(separator: "\n") ?? "The uninstall state could not be verified.")
                }
                if current.runtime == nil {
                    try UninstallFiles.preflightRuntime(home: FileManager.default.homeDirectoryForCurrentUser)
                    try requireAutomationInactive()
                    try UninstallFiles.clearPreferenceDomain()
                    current.runtime = try UninstallFiles.captureRuntime(home: FileManager.default.homeDirectoryForCurrentUser)
                    try save(current, at: resumeURL)
                    state = current
                }
                try requireAutomationInactive()
                for tree in current.runtime ?? [] { try UninstallFiles.removeTree(tree) }
                try UninstallFiles.require(try UninstallFiles.runtimePaths(home: FileManager.default.homeDirectoryForCurrentUser).allSatisfy {
                    try !UninstallFiles.entryExists($0)
                }, "Some Phonto runtime files remain. They have been preserved for review.")
                if !current.appRemovalStarted {
                    try UninstallFiles.require(try UninstallFiles.snapshot(URL(fileURLWithPath: current.ticket.app.path)) == current.ticket.app,
                                               "The installation changed or moved after review and was preserved.")
                    current.appRemovalStarted = true
                    try save(current, at: resumeURL); state = current
                }
                try requireAutomationInactive()
                try UninstallFiles.removeApp(current.ticket.app, allowMissing: true)
                current.phase = .finalizing
                try save(current, at: resumeURL); state = current
                try requireAutomationInactive()
                let final = try await client.run(BackendArguments.finalizeUninstall(dryRun: false, planToken: report.planToken), command: .finalizeUninstall)
                try UninstallFiles.require(final.status == "finalized" && final.report?.cleanupPending == false,
                                           final.report?.blockers.joined(separator: "\n") ?? "Phonto recovery state still remains.")
                current.phase = .finalized
                try save(current, at: resumeURL); state = current
                finalized = true
                try finishCleanup(current, scratch: scratch, resumeURL: resumeURL,
                                  clearRuntime: clearOwnRuntime, presentFinish: showFinish)
                return
            } catch {
                if !showFailure(error, continuation: continuationApp) { return }
            }
        }
    }

    @MainActor private static func requireAutomationInactive() throws {
        try UninstallFiles.requireAutomationInactive(locationStateRoot: AutomationLocationProbeService.defaultDirectory)
    }

    private static func requirePrivateScratch(_ scratch: URL) throws {
        try UninstallFiles.rejectSymlinks(scratch)
        let attrs = try FileManager.default.attributesOfItem(atPath: scratch.path)
        try UninstallFiles.require((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o700 &&
                                   (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid(),
                                   "The uninstall helper directory is not private to this account.")
    }

    private static func validateContinuation(_ state: ResumeState, scratch: URL) throws {
        try requirePrivateScratch(scratch)
        let ticket = state.ticket
        try UninstallFiles.validateManifest(state.scratch)
        try UninstallFiles.validateManifest(ticket.app.tree)
        for runtime in state.runtime ?? [] { try UninstallFiles.validateManifest(runtime) }
        try UninstallFiles.require(ticket.version == 1 && state.scratch.path == scratch.path &&
                                   ticket.app.tree.path == ticket.app.path && URL(fileURLWithPath: ticket.app.path).pathExtension == "app",
                                   "The continuation record has invalid cleanup roots.")
        let initial = try requireRoot(state.scratch)
        let now = try requireRoot(UninstallFiles.captureTree(scratch))
        try UninstallFiles.require(initial.device == now.device && initial.inode == now.inode, "The uninstall helper directory was replaced.")
        let allowed = Set(UninstallFiles.runtimePaths(home: FileManager.default.homeDirectoryForCurrentUser).map(\.path))
        try UninstallFiles.require((state.runtime ?? []).allSatisfy { allowed.contains($0.path) }, "The continuation record contains an unrelated runtime path.")
        let appRoot = try requireRoot(ticket.app.tree)
        try UninstallFiles.require(appRoot.directory && appRoot.device == ticket.app.device && appRoot.inode == ticket.app.inode,
                                   "The continuation application identity is inconsistent.")
        // An existing Info.plist must still identify Phonto. A missing file is
        // permitted only as a known entry of a partially removed bundle.
        let info = URL(fileURLWithPath: ticket.app.path).appendingPathComponent("Contents/Info.plist")
        if state.handoffCommitted && FileManager.default.fileExists(atPath: info.path) {
            try UninstallFiles.rejectSymlinks(info)
            let value = try PropertyListSerialization.propertyList(from: Data(contentsOf: info), format: nil) as? [String: Any]
            try UninstallFiles.require(value?["CFBundleIdentifier"] as? String == UninstallFiles.bundleID &&
                                       value?["CFBundleExecutable"] as? String == "PhontoManager", "The continuation points to a different application.")
        }
    }

    private static func requireRoot(_ snapshot: UninstallTreeSnapshot) throws -> UninstallFileRecord {
        guard let root = snapshot.entries.first(where: { $0.relativePath.isEmpty }) else {
            throw BackendFailure(code: "uninstall_blocked", message: "The continuation record has no directory identity.")
        }
        return root
    }

    private static func save(_ state: ResumeState, at url: URL) throws {
        try UninstallFiles.rejectSymlinks(url)
        let data = try JSONEncoder().encode(state)
        try data.write(to: url, options: .atomic)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        try UninstallFiles.require(fd >= 0, "The continuation record changed while saving.")
        defer { close(fd) }
        try UninstallFiles.require(fchmod(fd, 0o600) == 0, "The continuation record permissions could not be secured.")
        try UninstallFiles.require(fsync(fd) == 0, "The continuation record could not be saved durably.")
        let directoryFD = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        try UninstallFiles.require(directoryFD >= 0, "The continuation directory could not be opened safely.")
        defer { close(directoryFD) }
        try UninstallFiles.require(fsync(directoryFD) == 0, "The continuation directory could not be saved durably.")
    }

    static func readResume(_ url: URL) throws -> Data {
        try UninstallFiles.rejectSymlinks(url)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        try UninstallFiles.require(fd >= 0, "The continuation record could not be opened safely.")
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        try UninstallFiles.require(fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == geteuid() &&
                                   info.st_mode & 0o777 == 0o600 && info.st_nlink == 1 && info.st_size < 2_000_000,
                                   "The continuation record is not a private regular file.")
        guard let data = try handle.read(upToCount: 2_000_000) else {
            throw BackendFailure(code: "uninstall_blocked", message: "The continuation record is empty.")
        }
        return data
    }

    private static func inspectScratch(_ state: ResumeState, scratch: URL, resumeURL: URL) throws -> UninstallTreeSnapshot? {
        try UninstallFiles.require(state.scratch.path == scratch.path && resumeURL.path == scratch.appendingPathComponent("resume.json").path,
                                   "The continuation record points outside the actual helper directory.")
        try UninstallFiles.validateManifest(state.scratch)
        guard try UninstallFiles.entryExists(scratch) else { return nil }
        try requirePrivateScratch(scratch)
        let original = Dictionary(uniqueKeysWithValues: state.scratch.entries.map { ($0.relativePath, $0) })
        let current = try UninstallFiles.captureTree(scratch)
        try UninstallFiles.require(current.entries.allSatisfy { entry in
            entry.relativePath == "resume.json" || original[entry.relativePath] == entry
        }, "The temporary helper contains unexpected files and was preserved.")
        try UninstallFiles.preflightRemoval(current)
        return current
    }

    static func cleanupScratch(_ state: ResumeState, scratch: URL, resumeURL: URL) throws {
        guard let current = try inspectScratch(state, scratch: scratch, resumeURL: resumeURL) else { return }
        try UninstallFiles.removeTree(current, last: ["Phonto Uninstaller.app", "Phonto Uninstaller.app/Contents/Info.plist",
                                                     "Phonto Uninstaller.app/Contents/MacOS/PhontoUninstaller", "resume.json"])
    }

    /// Keep a launchable continuation until its runtime cleanup has succeeded
    /// both before and after AppKit presents the final acknowledgement. Only
    /// the last filesystem removals remain after this point; they are not atomic.
    @MainActor static func finishCleanup(_ state: ResumeState, scratch: URL, resumeURL: URL,
                                         clearRuntime: () throws -> Void, presentFinish: () -> Void) throws {
        try UninstallFiles.require(state.handoffCommitted && state.phase == .finalized,
                                   "The explicit handoff and application finalization must complete before removing the continuation.")
        try finishHelperFiles(state, scratch: scratch, resumeURL: resumeURL, clearRuntime: clearRuntime, presentFinish: presentFinish)
    }

    @MainActor static func finishTemporaryCleanup(_ state: ResumeState, scratch: URL, resumeURL: URL,
                                                  clearRuntime: () throws -> Void, presentFinish: () -> Void) throws {
        try UninstallFiles.require(!state.handoffCommitted, "A committed uninstall must continue its verified finalization workflow.")
        try finishHelperFiles(state, scratch: scratch, resumeURL: resumeURL, clearRuntime: clearRuntime, presentFinish: presentFinish)
    }

    @MainActor private static func finishHelperFiles(_ state: ResumeState, scratch: URL, resumeURL: URL,
                                                    clearRuntime: () throws -> Void, presentFinish: () -> Void) throws {
        _ = try inspectScratch(state, scratch: scratch, resumeURL: resumeURL)
        try clearRuntime()
        presentFinish()
        // The final window may have written a new preference or saved state.
        try clearRuntime()
        try cleanupScratch(state, scratch: scratch, resumeURL: resumeURL)
    }

    @MainActor private static func configureLanguage(_ language: String, savedText: [String: String]? = nil) {
        var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["AppleLanguages"] = [language == "zh-Hans" ? "zh-Hans" : "en-US"]
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        if let savedText, !savedText.isEmpty { text = savedText; return }
        // Keep every final-dialog string in memory before removing our own
        // signed resource bundle at the end of successful cleanup.
        text = ["finish": L10n.text("maintenance.uninstalled"), "finishDetail": L10n.text("maintenance.uninstalled_detail"),
                "finishButton": L10n.text("maintenance.finish"),
                "temporary": L10n.text("maintenance.temporary_cleanup"), "temporaryDetail": L10n.text("maintenance.temporary_cleanup_detail"),
                "close": L10n.text("ui.common.close"), "partial": L10n.text("maintenance.partial"),
                "partialDetail": L10n.text("maintenance.partial_detail"), "continuation": L10n.text("maintenance.continuation"),
                "retry": L10n.text("maintenance.retry"), "reveal": L10n.text("maintenance.reveal_continuation")]
    }

    @MainActor private static func prepareApplication() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
    }

    private static func clearOwnRuntime() throws {
        try UninstallFiles.removeRuntime(home: FileManager.default.homeDirectoryForCurrentUser, helper: true,
                                         clearPreferences: { try UninstallFiles.clearPreferenceDomain(helper: true) })
    }

    @MainActor private static func showFinish() {
        prepareApplication()
        let alert = NSAlert()
        alert.messageText = text["finish"] ?? "Phonto Native and its wallpapers were removed"
        alert.informativeText = text["finishDetail"] ?? "Your original videos and other wallpaper collections were preserved. Choose Finish to remove this temporary uninstaller and its remaining runtime files, then exit."
        alert.addButton(withTitle: text["finishButton"] ?? "Finish")
        alert.runModal()
    }

    @MainActor private static func showTemporaryFinish() {
        prepareApplication()
        let alert = NSAlert()
        alert.messageText = text["temporary"] ?? "Only the temporary uninstaller will be removed"
        alert.informativeText = text["temporaryDetail"] ?? "Choose Finish to remove this temporary helper and its runtime files. Phonto Native, its preferences, and the current wallpaper state will remain unchanged. Open Phonto Native again to review or continue uninstalling."
        alert.addButton(withTitle: text["finishButton"] ?? "Finish")
        alert.runModal()
    }

    @MainActor private static func showFailure(_ error: Error, continuation: URL) -> Bool {
        prepareApplication()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = text["partial"] ?? "Uninstall is not complete"
        alert.informativeText = (text["partialDetail"] ?? "Some cleanup files remain.") + "\n\n" + ((error as? BackendFailure)?.message ?? error.localizedDescription) +
            "\n\n" + (text["continuation"] ?? "Continue later using this application:") + "\n" + continuation.path
        alert.addButton(withTitle: text["retry"] ?? "Retry")
        alert.addButton(withTitle: text["reveal"] ?? "Show Continuation")
        alert.addButton(withTitle: text["close"] ?? "Close")
        let response = alert.runModal()
        if response == .alertSecondButtonReturn { NSWorkspace.shared.activateFileViewerSelecting([continuation]) }
        return response == .alertFirstButtonReturn
    }
}
