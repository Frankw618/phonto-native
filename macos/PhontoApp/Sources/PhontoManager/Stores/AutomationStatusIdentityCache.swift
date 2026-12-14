import Darwin
import Foundation
import PhontoCore

/// A read-only presentation cache. Registration, recovery, and backend writes
/// must continue to inspect their installation directly at their own boundaries.
@MainActor
final class AutomationStatusIdentityCache {
    typealias Inspector = (URL) throws -> AutomationAppIdentity

    private struct Stamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let mode: mode_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ value: stat) {
            device = value.st_dev; inode = value.st_ino; mode = value.st_mode; size = value.st_size
            modifiedSeconds = value.st_mtimespec.tv_sec; modifiedNanoseconds = value.st_mtimespec.tv_nsec
            changedSeconds = value.st_ctimespec.tv_sec; changedNanoseconds = value.st_ctimespec.tv_nsec
        }
    }

    private struct Ancestor: Equatable {
        let path: String
        let device: dev_t
        let inode: ino_t
        let mode: mode_t
    }

    private struct Fingerprint: Equatable {
        let appPath: String
        let ancestors: [Ancestor]
        /// A nil stamp records an absent optional layout path, so adding a
        /// conflicting legacy/nested helper cannot reuse an older identity.
        let entries: [Stamp?]
    }

    private let inspector: Inspector
    private var cached: (fingerprint: Fingerprint, identity: AutomationAppIdentity)?

    init(inspector: @escaping Inspector = {
        try AutomationInstallation.inspectAppIdentity(appURL: $0, verifySignature: false)
    }) {
        self.inspector = inspector
    }

    func identity(for appURL: URL) throws -> AutomationAppIdentity {
        do {
            let before = try fingerprint(appURL)
            if let cached, cached.fingerprint == before { return cached.identity }
            cached = nil
            let identity = try inspector(URL(fileURLWithPath: before.appPath))
            let after = try fingerprint(appURL)
            guard before == after,
                  try canonicalPath(URL(fileURLWithPath: identity.appPath)) == after.appPath else {
                throw failure("The application changed during status inspection. Refresh its status again.")
            }
            cached = (after, identity)
            return identity
        } catch {
            invalidate()
            throw error
        }
    }

    func invalidate() { cached = nil }

    private func fingerprint(_ appURL: URL) throws -> Fingerprint {
        let app = URL(fileURLWithPath: try canonicalPath(appURL))
        var ancestors: [Ancestor] = []
        var ancestor = app.deletingLastPathComponent()
        while true {
            let value = try read(ancestor, kind: S_IFDIR, optional: false)!
            // Parent directory traffic must not invalidate an unchanged app.
            // Their identity and type are still checked on every poll.
            ancestors.append(Ancestor(path: ancestor.path, device: value.device, inode: value.inode, mode: value.mode))
            if ancestor.path == "/" { break }
            ancestor.deleteLastPathComponent()
        }
        let helper = AutomationInstallation.helperAppPath
        let paths: [(String, mode_t, Bool)] = [
            ("", S_IFDIR, false),
            ("Contents", S_IFDIR, false),
            ("Contents/Info.plist", S_IFREG, false),
            ("Contents/Resources", S_IFDIR, false),
            ("Contents/Resources/BuildManifest.json", S_IFREG, false),
            ("Contents/Helpers", S_IFDIR, false),
            (AutomationInstallation.backendPath, S_IFREG, false),
            (AutomationInstallation.legacyAgentPath, S_IFREG, true),
            (helper, S_IFDIR, true),
            (helper + "/Contents", S_IFDIR, true),
            (helper + "/Contents/Info.plist", S_IFREG, true),
            (helper + "/Contents/MacOS", S_IFDIR, true),
            (AutomationInstallation.agentPath, S_IFREG, true)
        ]
        let entries = try paths.map { relative, kind, optional in
            try read(relative.isEmpty ? app : app.appendingPathComponent(relative), kind: kind, optional: optional)
        }
        return Fingerprint(appPath: app.path, ancestors: ancestors, entries: entries)
    }

    private func canonicalPath(_ url: URL) throws -> String {
        guard url.isFileURL else { throw failure("The status installation path is not a file URL.") }
        // Only the inspector's root-owned /var and /tmp aliases are accepted.
        // Foundation can retain those aliases even after resolving symlinks;
        // realpath gives lstat the actual directory ancestry to fingerprint.
        try UninstallFiles.rejectSymlinks(url)
        guard let resolved = realpath(url.path, nil) else {
            throw failure("The application path is unavailable during status inspection.")
        }
        defer { free(resolved) }
        try UninstallFiles.rejectSymlinks(url)
        return String(cString: resolved)
    }

    private func read(_ url: URL, kind: mode_t, optional: Bool) throws -> Stamp? {
        var value = stat()
        guard lstat(url.path, &value) == 0 else {
            if optional, errno == ENOENT { return nil }
            throw failure("An application path is unavailable during status inspection: \(url.lastPathComponent)")
        }
        guard value.st_mode & S_IFMT == kind else {
            throw failure("An application path has an unexpected type during status inspection: \(url.lastPathComponent)")
        }
        return Stamp(value)
    }

    private func failure(_ message: String) -> BackendFailure {
        BackendFailure(code: "automation_blocked", message: message)
    }
}
