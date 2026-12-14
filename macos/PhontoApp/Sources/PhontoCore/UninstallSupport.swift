import Foundation
import CryptoKit
import Darwin

/// A reviewed installation is pinned by directory identity and all regular
/// file contents. This is intentionally independent of wallpaper ownership.
public struct UninstallAppSnapshot: Codable, Sendable, Equatable {
    public let path: String
    public let device: UInt64
    public let inode: UInt64
    public let digest: String
    public let bytes: UInt64
    public let tree: UninstallTreeSnapshot
}

public struct UninstallFileRecord: Codable, Sendable, Equatable {
    public let relativePath: String
    public let device: UInt64
    public let inode: UInt64
    public let directory: Bool
    public let digest: String?
}

public struct UninstallTreeSnapshot: Codable, Sendable, Equatable {
    public let path: String
    public let entries: [UninstallFileRecord]
}

public struct UninstallTicket: Codable, Sendable {
    public let version: Int
    public let parentPID: Int32
    public let parentLaunchDate: Date
    public let app: UninstallAppSnapshot
    public let language: String
    public init(parentPID: Int32, parentLaunchDate: Date, app: UninstallAppSnapshot, language: String) {
        version = 1; self.parentPID = parentPID; self.parentLaunchDate = parentLaunchDate
        self.app = app; self.language = language
    }
}

public enum UninstallFiles {
    public static let bundleID = "local.frank.phonto.manager"
    public static let helperBundleID = "local.frank.phonto.uninstaller"
    public static let automationBundleID = AutomationInstallation.agentBundleID

    public static func require(_ condition: Bool, _ detail: String) throws {
        guard condition else { throw BackendFailure(code: "uninstall_blocked", message: detail) }
    }

    /// The temporary uninstaller cannot inspect the parent's SMAppService by
    /// constructing it from its own bundle. Check process and retained-session
    /// evidence directly instead; either uncertainty or retained evidence blocks.
    public static func requireAutomationInactive(
        locationStateRoot: URL,
        processIsRunning: (() throws -> Bool)? = nil,
        hasRetainedState: ((URL) throws -> Bool)? = nil
    ) throws {
        let running = try (processIsRunning ?? automationProcessIsRunning)()
        try require(!running, "The automation helper is still running. Finish its location request or stop automatic switching, then retry uninstalling.")
        let retained = try (hasRetainedState ?? retainedLocationStateExists)(locationStateRoot)
        try require(!retained, "A location authorization or probe has retained state. Finish its explicit cleanup before uninstalling.")
    }

    private static func automationProcessIsRunning() throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-u", String(geteuid()), "-x", "PhontoAutomationAgent"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run(); process.waitUntilExit() }
        catch { throw BackendFailure(code: "uninstall_blocked", message: "Cannot inspect automation helper processes. Retry uninstalling after inspection is available.") }
        try require(process.terminationReason == .exit && [0, 1].contains(process.terminationStatus),
                    "Cannot establish whether the automation helper has exited. Runtime files were preserved.")
        return process.terminationStatus == 0
    }

    private static func retainedLocationStateExists(_ root: URL) throws -> Bool {
        try rejectSymlinks(root)
        // Even an empty directory or a lone lease requires the owning location
        // workflow to finish cleanup. Do not adopt or remove it here.
        return try entryExists(root)
    }

    public static func entryExists(_ url: URL) throws -> Bool {
        var value = stat()
        if lstat(url.path, &value) == 0 { return true }
        if errno == ENOENT { return false }
        throw BackendFailure(code: "uninstall_blocked", message: "Cannot inspect cleanup path: \(url.path)")
    }

    public static func rejectSymlinks(_ url: URL) throws {
        var node = url
        while node.path != "/" {
            var info = stat()
            if lstat(node.path, &info) == 0 {
                if info.st_mode & S_IFMT == S_IFLNK {
                    // macOS canonicalizes /private/var and /private/tmp in file
                    // URLs. Only these root-owned system aliases are accepted.
                    let known = ["/var": "private/var", "/tmp": "private/tmp"]
                    let destination = try FileManager.default.destinationOfSymbolicLink(atPath: node.path)
                    try require(info.st_uid == 0 && known[node.path] == destination,
                                "A cleanup path contains a symbolic link: \(node.path)")
                }
            } else if errno != ENOENT {
                throw BackendFailure(code: "uninstall_blocked", message: "Cannot inspect cleanup path: \(node.path)")
            }
            node.deleteLastPathComponent()
        }
    }

    public static func snapshot(_ app: URL, verifySignature: Bool = true, requireDeletable: Bool = true) throws -> UninstallAppSnapshot {
        try rejectSymlinks(app)
        let app = app.resolvingSymlinksInPath()
        try require(app.pathExtension == "app", "The running installation is not an application bundle.")
        let fm = FileManager.default
        var ancestor = app.deletingLastPathComponent()
        while ancestor.path != "/" {
            try require(!fm.fileExists(atPath: ancestor.appendingPathComponent(".git").path),
                        "This is a development checkout. Uninstall is available for an installed copy; source and build artifacts are preserved.")
            ancestor.deleteLastPathComponent()
        }
        let values = try app.resourceValues(forKeys: [.isDirectoryKey, .volumeIsReadOnlyKey])
        try require(values.isDirectory == true && values.volumeIsReadOnly != true, "The application is on a read-only volume. Install it in a writable Applications folder first.")
        if requireDeletable {
            try require(fm.isDeletableFile(atPath: app.path), "This account cannot delete this application. No wallpaper data has been changed.")
        }
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")), format: nil) as? [String: Any]
        try require(plist?["CFBundleIdentifier"] as? String == bundleID && plist?["CFBundleExecutable"] as? String == "PhontoManager", "The application identity does not match Phonto Native.")
        if verifySignature { try verifyCode(app) }
        var info = stat()
        try require(lstat(app.path, &info) == 0, "The application disappeared during inspection.")
        let inspection = try inspectTree(app)
        let snapshot = UninstallAppSnapshot(path: app.path, device: UInt64(info.st_dev), inode: info.st_ino,
                                            digest: inspection.digest, bytes: inspection.bytes, tree: inspection.tree)
        if requireDeletable { try preflightRemoval(snapshot.tree) }
        return snapshot
    }

    public static func verifyCode(_ url: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--verify", "--deep", "--strict", url.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        try require(process.terminationStatus == 0, "The application's code signature could not be verified.")
    }

    public static func treeDigest(_ root: URL) throws -> (String, UInt64) {
        let inspection = try inspectTree(root)
        return (inspection.digest, inspection.bytes)
    }

    private struct TreeInspection {
        let digest: String
        let bytes: UInt64
        let tree: UninstallTreeSnapshot
    }

    private static func digestRecords(_ records: [String]) throws -> String {
        let data = try JSONEncoder().encode(records)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// One read produces both kinds of evidence for this inspection stage.
    /// Aggregate paths retain their historical leading slash, while manifest
    /// paths do not. Each file digest remains the SHA of its standalone JSON
    /// record array, not the raw content SHA. Later preflights still read afresh.
    private static func inspectTree(_ root: URL) throws -> TreeInspection {
        let fm = FileManager.default
        var records: [String] = [], total: UInt64 = 0
        var entries: [UninstallFileRecord] = []
        func visit(_ url: URL, relative: String) throws {
            try rejectSymlinks(url)
            var before = stat()
            try require(lstat(url.path, &before) == 0, "A cleanup file disappeared during inspection: \(url.path)")
            let aggregatePath = relative.isEmpty ? "" : "/" + relative
            switch before.st_mode & S_IFMT {
            case S_IFDIR:
                records.append("d:\(aggregatePath)")
                entries.append(UninstallFileRecord(relativePath: relative, device: UInt64(before.st_dev), inode: before.st_ino,
                                                    directory: true, digest: nil))
                for name in try fm.contentsOfDirectory(atPath: url.path).sorted() {
                    try visit(url.appendingPathComponent(name), relative: relative.isEmpty ? name : relative + "/" + name)
                }
            case S_IFREG:
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                var opened = stat()
                try require(fstat(handle.fileDescriptor, &opened) == 0 && sameInspectionFile(before, opened),
                            "A cleanup file changed before it could be inspected: \(url.path)")
                var hash = SHA256(), length: UInt64 = 0
                while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
                    hash.update(data: data); length += UInt64(data.count)
                }
                var after = stat(), named = stat()
                try require(fstat(handle.fileDescriptor, &after) == 0 && lstat(url.path, &named) == 0 &&
                            sameInspectionFile(before, after) && sameInspectionFile(before, named),
                            "A cleanup file changed while it was inspected: \(url.path)")
                let sum = total.addingReportingOverflow(length)
                try require(!sum.overflow, "The installation exceeds the supported size.")
                total = sum.partialValue
                let content = hash.finalize().map { String(format: "%02x", $0) }.joined()
                records.append("f:\(aggregatePath):\(length):\(content)")
                let digest = try digestRecords(["f::\(length):\(content)"])
                entries.append(UninstallFileRecord(relativePath: relative, device: UInt64(before.st_dev), inode: before.st_ino,
                                                    directory: false, digest: digest))
            default: throw BackendFailure(code: "uninstall_blocked", message: "Unsupported file in cleanup path: \(url.path)")
            }
        }
        try visit(root, relative: "")
        return TreeInspection(digest: try digestRecords(records), bytes: total,
                              tree: UninstallTreeSnapshot(path: root.path, entries: entries))
    }

    private static func sameInspectionFile(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_mode == rhs.st_mode &&
            lhs.st_size == rhs.st_size && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec &&
            lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec &&
            lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
    }

    /// Exact current-user runtime locations. The Rust core alone owns the
    /// Phonto state directory and every path inside Apple's wallpaper store.
    public static func runtimePaths(home: URL, helper: Bool = false) -> [URL] {
        runtimePreferenceDomains(helper: helper).flatMap { identifier in
            ["Library/Preferences/\(identifier).plist", "Library/Caches/\(identifier)",
             "Library/Saved Application State/\(identifier).savedState", "Library/HTTPStorages/\(identifier)",
             "Library/WebKit/\(identifier)", "Library/Application Support/\(identifier)"].map { home.appendingPathComponent($0) }
        }
    }

    // Full app removal includes the stopped automation app. Temporary
    // uninstaller cleanup must never include either installed-app domain.
    private static func runtimePreferenceDomains(helper: Bool) -> [String] {
        helper ? [helperBundleID] : [bundleID, automationBundleID]
    }

    public static func preflightRuntime(home: URL, helper: Bool = false) throws {
        for path in try runtimePaths(home: home, helper: helper).filter({ try entryExists($0) }) {
            try rejectSymlinks(path)
            try preflightRemoval(captureTree(path))
        }
    }

    public static func captureTree(_ root: URL) throws -> UninstallTreeSnapshot {
        try inspectTree(root).tree
    }

    public static func validateManifest(_ expected: UninstallTreeSnapshot) throws {
        let root = URL(fileURLWithPath: expected.path)
        try require(root.path == expected.path && !expected.entries.isEmpty && expected.entries.contains { $0.relativePath.isEmpty },
                    "Invalid cleanup manifest root.")
        try require(Set(expected.entries.map(\.relativePath)).count == expected.entries.count && expected.entries.allSatisfy {
            $0.relativePath.isEmpty || (!$0.relativePath.hasPrefix("/") && $0.relativePath.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." })
        }, "Invalid cleanup manifest entry.")
    }

    /// Check the entire deletion set before removing its first entry. Foundation's
    /// isDeletableFile can return true for Finder-locked (UF_IMMUTABLE) files.
    public static func preflightRemoval(_ expected: UninstallTreeSnapshot) throws {
        try validateManifest(expected)
        let root = URL(fileURLWithPath: expected.path)
        try rejectSymlinks(root)
        guard try entryExists(root) else { return }
        let current = try captureTree(root)
        let records = Dictionary(uniqueKeysWithValues: expected.entries.map { ($0.relativePath, $0) })
        try require(current.entries.allSatisfy { records[$0.relativePath] == $0 },
                    "A cleanup path contains new or changed files and was preserved: \(root.path)")
        for entry in current.entries {
            let path = entry.relativePath.isEmpty ? root : root.appendingPathComponent(entry.relativePath)
            try requireRemovable(path)
        }
    }

    private static func requireRemovable(_ path: URL) throws {
        let blockedFlags = UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND)
        for node in [path, path.deletingLastPathComponent()] {
            var info = stat()
            try require(lstat(node.path, &info) == 0 && info.st_flags & blockedFlags == 0,
                        "A cleanup path is locked or append-only and has been preserved: \(node.path)")
        }
        try require(FileManager.default.isDeletableFile(atPath: path.path),
                    "A cleanup file cannot be removed by this account: \(path.path)")
    }

    /// Delete only pinned entries. Missing entries allow interrupted cleanup to
    /// resume; new or changed entries remain untouched. The final unlink/rmdir
    /// sequence is not atomic against process interruption or filesystem failure.
    public static func removeTree(_ expected: UninstallTreeSnapshot, last: [String] = []) throws {
        try preflightRemoval(expected)
        let root = URL(fileURLWithPath: expected.path)
        guard try entryExists(root) else { return }
        func priority(_ entry: UninstallFileRecord) -> Int {
            var priority = 0
            for (index, path) in last.enumerated() where entry.relativePath.isEmpty || entry.relativePath == path ||
                entry.relativePath.hasPrefix(path + "/") || path.hasPrefix(entry.relativePath + "/") { priority = index + 1 }
            return priority
        }
        for record in expected.entries.sorted(by: {
            let left = priority($0), right = priority($1)
            return left == right ? $0.relativePath.count > $1.relativePath.count : left < right
        }) {
            let path = record.relativePath.isEmpty ? root : root.appendingPathComponent(record.relativePath)
            try rejectSymlinks(path)
            var info = stat()
            if lstat(path.path, &info) != 0 {
                if errno == ENOENT { continue }
                throw BackendFailure(code: "uninstall_blocked", message: "Cannot inspect remaining cleanup file: \(path.path)")
            }
            try require(UInt64(info.st_dev) == record.device && info.st_ino == record.inode,
                        "A cleanup file was replaced and has been preserved: \(path.path)")
            if !record.directory {
                try require(info.st_mode & S_IFMT == S_IFREG && (try treeDigest(path).0) == record.digest,
                            "A cleanup file changed and has been preserved: \(path.path)")
            }
            try requireRemovable(path)
            let result = record.directory ? rmdir(path.path) : unlink(path.path)
            try require(result == 0 || errno == ENOENT, "A cleanup file could not be removed and was preserved: \(path.path)")
        }
    }

    public static func captureRuntime(home: URL, helper: Bool = false) throws -> [UninstallTreeSnapshot] {
        try preflightRuntime(home: home, helper: helper)
        return try runtimePaths(home: home, helper: helper).filter { try entryExists($0) }.map(captureTree)
    }

    public static func removeRuntime(home: URL, helper: Bool = false, clearPreferences: (() throws -> Void)? = nil) throws {
        try preflightRuntime(home: home, helper: helper)
        // The manager and automation helper have exited before full cleanup,
        // so AppKit cannot write back their state. Clear and synchronize each
        // defaults domain before snapshotting files left by the preferences service.
        if let clearPreferences { try clearPreferences() }
        else { try clearPreferenceDomain(helper: helper) }
        let snapshots = try captureRuntime(home: home, helper: helper)
        for snapshot in snapshots { try removeTree(snapshot) }
        try require(try runtimePaths(home: home, helper: helper).allSatisfy { try !entryExists($0) }, "Some Phonto runtime files remain.")
    }

    public static func clearPreferenceDomain(helper: Bool = false) throws {
        try clearPreferenceDomains(helper: helper, remove: {
            UserDefaults.standard.removePersistentDomain(forName: $0)
        }, synchronize: {
            CFPreferencesAppSynchronize($0 as CFString)
        })
    }

    /// Testable preferences-service seam; fixtures never use real app domains.
    static func clearPreferenceDomains(helper: Bool, remove: (String) -> Void,
                                       synchronize: (String) -> Bool) throws {
        for identifier in runtimePreferenceDomains(helper: helper) {
            remove(identifier)
            try require(synchronize(identifier), "The preferences service did not confirm removal of \(identifier). Retry cleanup before removing runtime files.")
        }
    }

    public static func removeApp(_ expected: UninstallAppSnapshot, allowMissing: Bool = false) throws {
        let root = expected.tree.entries.first { $0.relativePath.isEmpty }
        try require(expected.tree.path == expected.path && URL(fileURLWithPath: expected.path).pathExtension == "app" &&
                    root?.device == expected.device && root?.inode == expected.inode && root?.directory == true,
                    "The application cleanup manifest has inconsistent scope or identity.")
        if !allowMissing {
            try require(try snapshot(URL(fileURLWithPath: expected.path)) == expected,
                        "The application changed or moved after review and has been preserved.")
        }
        try removeTree(expected.tree)
    }
}
