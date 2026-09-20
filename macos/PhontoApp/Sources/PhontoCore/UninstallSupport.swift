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

    public static func require(_ condition: Bool, _ detail: String) throws {
        guard condition else { throw BackendFailure(code: "uninstall_blocked", message: detail) }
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
        let (digest, bytes) = try treeDigest(app)
        let snapshot = UninstallAppSnapshot(path: app.path, device: UInt64(info.st_dev), inode: info.st_ino, digest: digest, bytes: bytes,
                                            tree: try captureTree(app))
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
        let fm = FileManager.default
        var records: [String] = [], total: UInt64 = 0
        func visit(_ url: URL, relative: String) throws {
            try rejectSymlinks(url)
            let attributes = try fm.attributesOfItem(atPath: url.path)
            switch attributes[.type] as? FileAttributeType {
            case .typeDirectory:
                records.append("d:\(relative)")
                for name in try fm.contentsOfDirectory(atPath: url.path).sorted() {
                    try visit(url.appendingPathComponent(name), relative: relative + "/" + name)
                }
            case .typeRegular:
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                var hash = SHA256(), length: UInt64 = 0
                while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
                    hash.update(data: data); length += UInt64(data.count)
                }
                let sum = total.addingReportingOverflow(length)
                try require(!sum.overflow, "The installation exceeds the supported size.")
                total = sum.partialValue
                records.append("f:\(relative):\(length):\(hash.finalize().map { String(format: "%02x", $0) }.joined())")
            default: throw BackendFailure(code: "uninstall_blocked", message: "Unsupported file in cleanup path: \(url.path)")
            }
        }
        try visit(root, relative: "")
        let data = try JSONEncoder().encode(records)
        return (SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), total)
    }

    /// Exact current-user runtime locations. The Rust core alone owns the
    /// Phonto state directory and every path inside Apple's wallpaper store.
    public static func runtimePaths(home: URL, helper: Bool = false) -> [URL] {
        let identifier = helper ? helperBundleID : bundleID
        return ["Library/Preferences/\(identifier).plist", "Library/Caches/\(identifier)",
         "Library/Saved Application State/\(identifier).savedState", "Library/HTTPStorages/\(identifier)",
         "Library/WebKit/\(identifier)", "Library/Application Support/\(identifier)"].map { home.appendingPathComponent($0) }
    }

    public static func preflightRuntime(home: URL, helper: Bool = false) throws {
        for path in try runtimePaths(home: home, helper: helper).filter({ try entryExists($0) }) {
            try rejectSymlinks(path)
            try preflightRemoval(captureTree(path))
        }
    }

    public static func captureTree(_ root: URL) throws -> UninstallTreeSnapshot {
        var entries: [UninstallFileRecord] = []
        func visit(_ path: URL, relative: String) throws {
            try rejectSymlinks(path)
            var info = stat()
            try require(lstat(path.path, &info) == 0, "A cleanup file disappeared during inspection: \(path.path)")
            let directory = info.st_mode & S_IFMT == S_IFDIR
            try require(directory || info.st_mode & S_IFMT == S_IFREG, "Unsupported cleanup file: \(path.path)")
            let digest = directory ? nil : try treeDigest(path).0
            entries.append(UninstallFileRecord(relativePath: relative, device: UInt64(info.st_dev), inode: info.st_ino,
                                                directory: directory, digest: digest))
            if directory {
                for name in try FileManager.default.contentsOfDirectory(atPath: path.path).sorted() {
                    try visit(path.appendingPathComponent(name), relative: relative.isEmpty ? name : relative + "/" + name)
                }
            }
        }
        try visit(root, relative: "")
        return UninstallTreeSnapshot(path: root.path, entries: entries)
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

    public static func removeRuntime(home: URL, helper: Bool = false, clearPreferences: () -> Void = { clearPreferenceDomain() }) throws {
        try preflightRuntime(home: home, helper: helper)
        // The manager has exited before this call, so AppKit cannot write back
        // its window state. Clear the defaults service as well as the plist.
        clearPreferences()
        let snapshots = try captureRuntime(home: home, helper: helper)
        for snapshot in snapshots { try removeTree(snapshot) }
        try require(try runtimePaths(home: home, helper: helper).allSatisfy { try !entryExists($0) }, "Some Phonto runtime files remain.")
    }

    public static func clearPreferenceDomain(helper: Bool = false) {
        let identifier = helper ? helperBundleID : bundleID
        UserDefaults.standard.removePersistentDomain(forName: identifier)
        CFPreferencesAppSynchronize(identifier as CFString)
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
