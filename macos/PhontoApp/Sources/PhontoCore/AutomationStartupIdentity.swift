import Darwin
import Foundation

/// A single startup attempt's observation proof, never a persistent authority
/// cache. Complete signature/content checks bracket the wait and every new
/// registration boundary. Cheap observations still check every bundle entry.
@MainActor
final class AutomationStartupIdentity {
    typealias Inspector = @MainActor () async throws -> AutomationAppIdentity
    private let inspector: Inspector
    private let metadata: () throws -> Data
    private var baseline: (identity: AutomationAppIdentity, metadata: Data)?

    init(appURL: URL, synchronousInspector: (() throws -> AutomationAppIdentity)? = nil,
         inspector: Inspector? = nil, metadata: (() throws -> Data)? = nil) {
        if let inspector { self.inspector = inspector }
        else if let synchronousInspector {
            // Existing isolated fixtures/adapters keep their injected behavior.
            self.inspector = { try synchronousInspector() }
        } else {
            self.inspector = { try await Self.inspectOffMain(appURL: appURL) }
        }
        if let metadata { self.metadata = metadata }
        else if let synchronousInspector {
            self.metadata = {
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                return try encoder.encode(synchronousInspector())
            }
        } else {
            self.metadata = { try Self.fingerprint(appURL) }
        }
    }

    func prepare() async throws -> AutomationAppIdentity {
        try Task.checkCancellation()
        let before = try metadata()
        let identity = try await inspector()
        try Task.checkCancellation()
        guard try metadata() == before else { throw changed() }
        baseline = (identity, before)
        return identity
    }

    func observe() throws {
        guard let baseline, try metadata() == baseline.metadata else { throw changed() }
    }

    func verify() async throws {
        try Task.checkCancellation()
        try observe()
        guard let baseline else { throw changed() }
        let identity = try await inspector()
        try Task.checkCancellation()
        try observe()
        guard identity == baseline.identity else { throw changed() }
    }

    private func changed() -> BackendFailure {
        AutomationInstallation.failure("The installed application changed during background startup.")
    }

    nonisolated static func inspectOffMain(appURL: URL,
        inspection: @escaping @Sendable (URL) throws -> AutomationAppIdentity = {
            try AutomationInstallation.inspectAppIdentity(appURL: $0)
        }) async throws -> AutomationAppIdentity {
        try await Task.detached(priority: .userInitiated) { try inspection(appURL) }.value
    }

    private struct Entry: Codable {
        let path: String
        let device: Int64
        let inode: UInt64
        let mode: UInt32
        let owner: UInt32
        let group: UInt32
        let links: UInt32
        let size: Int64
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
        let changedSeconds: Int64
        let changedNanoseconds: Int64
    }

    private struct Ancestor: Codable {
        let path: String
        let device: Int64
        let inode: UInt64
        let mode: UInt32
    }

    private struct Fingerprint: Codable {
        let path: String
        let ancestors: [Ancestor]
        let entries: [Entry]
    }

    /// No file contents, hashes or subprocesses are read here. Access times
    /// are deliberately excluded: the complete verifier itself reads files.
    nonisolated static func fingerprint(_ appURL: URL) throws -> Data {
        try UninstallFiles.rejectSymlinks(appURL)
        guard let resolved = realpath(appURL.path, nil) else {
            throw AutomationInstallation.failure("The startup installation path is unavailable.")
        }
        defer { free(resolved) }
        let app = URL(fileURLWithPath: String(cString: resolved))
        try UninstallFiles.rejectSymlinks(appURL)
        var entries: [Entry] = []
        func read(_ path: URL) throws -> stat {
            var value = stat()
            guard lstat(path.path, &value) == 0,
                  value.st_mode & S_IFMT == S_IFDIR || value.st_mode & S_IFMT == S_IFREG else {
                throw AutomationInstallation.failure("A startup installation entry is missing or has an unsafe type.")
            }
            return value
        }
        func walk(_ path: URL, name: String) throws {
            let value = try read(path)
            entries.append(Entry(path: name, device: Int64(value.st_dev), inode: value.st_ino,
                mode: UInt32(value.st_mode), owner: value.st_uid, group: value.st_gid,
                links: UInt32(value.st_nlink), size: value.st_size,
                modifiedSeconds: Int64(value.st_mtimespec.tv_sec), modifiedNanoseconds: Int64(value.st_mtimespec.tv_nsec),
                changedSeconds: Int64(value.st_ctimespec.tv_sec), changedNanoseconds: Int64(value.st_ctimespec.tv_nsec)))
            if value.st_mode & S_IFMT == S_IFDIR {
                for child in try FileManager.default.contentsOfDirectory(atPath: path.path).sorted() {
                    try walk(path.appendingPathComponent(child), name: name + "/" + child)
                }
            }
        }
        try walk(app, name: ".")
        var ancestors: [Ancestor] = []
        var parent = app.deletingLastPathComponent()
        while true {
            let value = try read(parent)
            guard value.st_mode & S_IFMT == S_IFDIR else {
                throw AutomationInstallation.failure("The startup installation ancestry changed.")
            }
            ancestors.append(Ancestor(path: parent.path, device: Int64(value.st_dev), inode: value.st_ino,
                mode: UInt32(value.st_mode)))
            if parent.path == "/" { break }
            parent.deleteLastPathComponent()
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(Fingerprint(path: app.path, ancestors: ancestors, entries: entries))
    }
}
