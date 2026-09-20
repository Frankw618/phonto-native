import AppKit
import Foundation
import Darwin
import PhontoCore

/// A prepared helper cannot delete anything until it receives the explicit
/// commit message. EOF before that message only removes its own scratch copy.
final class UninstallSession: @unchecked Sendable {
    let snapshot: UninstallAppSnapshot
    private let process: Process
    private let input: FileHandle
    private let directory: URL
    private var committed = false

    private init(snapshot: UninstallAppSnapshot, process: Process, input: FileHandle, directory: URL) {
        self.snapshot = snapshot; self.process = process; self.input = input; self.directory = directory
    }

    @MainActor static func prepare() async throws -> UninstallSession {
        try UninstallFiles.rejectSymlinks(Bundle.main.bundleURL)
        let bundle = Bundle.main.bundleURL.resolvingSymlinksInPath()
        guard let app = NSRunningApplication(processIdentifier: ProcessInfo.processInfo.processIdentifier), let launchDate = app.launchDate else {
            throw BackendFailure(code: "uninstall_blocked", message: "The running application identity could not be established.")
        }
        try UninstallFiles.require(NSRunningApplication.runningApplications(withBundleIdentifier: UninstallFiles.bundleID).allSatisfy { $0 == app },
                                   "Another Phonto application is running. Quit it before uninstalling.")
        let pid = app.processIdentifier, language = AppLanguage.current.rawValue
        return try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let snapshot = try UninstallFiles.snapshot(bundle)
            try UninstallFiles.preflightRuntime(home: fm.homeDirectoryForCurrentUser)
            try UninstallFiles.preflightRuntime(home: fm.homeDirectoryForCurrentUser, helper: true)
            let directory = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("phonto-uninstall-\(UUID().uuidString)")
            try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            var ownedTrees = [try UninstallFiles.captureTree(directory)]
            do {
                for (source, name) in [("Contents/Helpers/PhontoUninstaller.app", "Phonto Uninstaller.app"),
                                       ("Contents/Helpers/phonto", "phonto")] {
                    let original = bundle.appendingPathComponent(source), copy = directory.appendingPathComponent(name)
                    try fm.copyItem(at: original, to: copy)
                    ownedTrees.append(try UninstallFiles.captureTree(copy))
                    try UninstallFiles.require(try UninstallFiles.treeDigest(original).0 == UninstallFiles.treeDigest(copy).0,
                                               "The uninstall helper copy could not be verified.")
                }
                try UninstallFiles.verifyCode(directory.appendingPathComponent("Phonto Uninstaller.app"))
                try UninstallFiles.verifyCode(directory.appendingPathComponent("phonto"))
                let process = Process(), input = Pipe(), output = Pipe()
                process.executableURL = directory.appendingPathComponent("Phonto Uninstaller.app/Contents/MacOS/PhontoUninstaller")
                process.arguments = ["--handshake"]
                process.standardInput = input; process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                try process.run()
                var accepted = false
                defer { if !accepted { try? input.fileHandleForWriting.close() } }
                let ticket = UninstallTicket(parentPID: pid, parentLaunchDate: launchDate, app: snapshot, language: language)
                var data = try JSONEncoder().encode(ticket); data.append(10)
                try input.fileHandleForWriting.write(contentsOf: data)
                // A bounded poll prevents a broken helper from leaving the
                // confirmation action spinning indefinitely.
                var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
                guard poll(&descriptor, 1, 15_000) > 0 else {
                    try? input.fileHandleForWriting.close()
                    throw BackendFailure(code: "uninstall_blocked", message: "The uninstall helper did not become ready. No wallpaper data was changed.")
                }
                let reply = output.fileHandleForReading.availableData
                try UninstallFiles.require(String(data: reply, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) == "ready", "The uninstall helper failed its preflight. No wallpaper data was changed.")
                try output.fileHandleForReading.close()
                accepted = true
                return UninstallSession(snapshot: snapshot, process: process, input: input.fileHandleForWriting, directory: directory)
            } catch {
                for tree in ownedTrees.reversed() { try? UninstallFiles.removeTree(tree) }
                throw error
            }
        }.value
    }

    func handOff() throws {
        try UninstallFiles.require(process.isRunning, "The uninstall helper exited before handoff. The application was preserved.")
        try input.write(contentsOf: Data("commit\n".utf8))
        committed = true
        try input.close()
    }

    func cancel() {
        guard !committed else { return }
        try? input.close()
        // The helper owns removal of its private temporary copy after EOF.
    }

    func cancelAndWait() async throws {
        cancel()
        let process = process, directory = directory
        try await Task.detached {
            process.waitUntilExit()
            try UninstallFiles.require(process.terminationStatus == 0 && !UninstallFiles.entryExists(directory),
                                       "The cancelled helper did not clean up its temporary files.")
        }.value
    }

    deinit { if !committed { try? input.close() } }
}
