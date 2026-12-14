import CryptoKit
import Darwin
import Foundation
import Testing
@testable import PhontoCore

private func snapshotFixtureRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("phonto-snapshot-contract-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

/// Independent copy of the pre-consolidation aggregate format, using small
/// fixture reads. It intentionally does not call either production inspector.
private func legacySnapshotDigest(_ root: URL) throws -> (String, UInt64) {
    var records: [String] = []
    var bytes: UInt64 = 0
    func visit(_ url: URL, relative: String) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        switch attributes[.type] as? FileAttributeType {
        case .typeDirectory:
            records.append("d:\(relative)")
            for name in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() {
                try visit(url.appendingPathComponent(name), relative: relative + "/" + name)
            }
        case .typeRegular:
            let data = try Data(contentsOf: url)
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            bytes += UInt64(data.count)
            records.append("f:\(relative):\(data.count):\(hash)")
        default:
            throw CocoaError(.fileReadUnsupportedScheme)
        }
    }
    try visit(root, relative: "")
    let encoded = try JSONEncoder().encode(records)
    return (SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined(), bytes)
}

@Test func uninstallSnapshotKeepsKnownStandaloneAndEmptyDirectoryDigests() throws {
    let root = try snapshotFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let empty = root.appendingPathComponent("empty")
    try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
    #expect(try UninstallFiles.treeDigest(empty).0 == "78652151ec0feae79b59cd8a6ac7ead7497499ae3369b5c6d035d2a4ad898648")
    let file = root.appendingPathComponent("abc")
    try Data("abc".utf8).write(to: file)
    let result = try UninstallFiles.treeDigest(file)
    #expect(result.0 == "c255b48a1f3b92ec1802c1282c3136b641e0a63cb54a56c042ac7485b5b02876" && result.1 == 3)
    let tree = try UninstallFiles.captureTree(file)
    #expect(tree.entries.count == 1 && tree.entries[0].relativePath.isEmpty && !tree.entries[0].directory)
    #expect(tree.entries[0].digest == result.0)
}

@Test func uninstallSnapshotSingleInspectionMatchesLegacyAggregateAndEveryFileRecord() throws {
    let root = try snapshotFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let app = root.appendingPathComponent("Phonto.app")
    let resources = app.appendingPathComponent("Contents/Resources")
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: app.appendingPathComponent("Empty"), withIntermediateDirectories: false)
    let metadata = ["CFBundleIdentifier": UninstallFiles.bundleID, "CFBundleExecutable": "PhontoManager"]
    try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0)
        .write(to: app.appendingPathComponent("Contents/Info.plist"))
    try Data("abc".utf8).write(to: resources.appendingPathComponent("a.txt"))
    try Data().write(to: resources.appendingPathComponent("space name"))
    try Data("纯合成 fixture\n".utf8).write(to: resources.appendingPathComponent("说明.txt"))
    try Data(repeating: 0xa5, count: 2 * 1_024 * 1_024 + 17).write(to: resources.appendingPathComponent("large.bin"))
    let legacy = try legacySnapshotDigest(app)
    let snapshot = try UninstallFiles.snapshot(app, verifySignature: false)
    #expect(snapshot.digest == legacy.0 && snapshot.bytes == legacy.1)
    #expect(try snapshot.tree == UninstallFiles.captureTree(app))
    #expect(try UninstallFiles.treeDigest(app).0 == legacy.0)
    for entry in snapshot.tree.entries {
        #expect(!entry.relativePath.hasPrefix("/"))
        let path = entry.relativePath.isEmpty ? app : app.appendingPathComponent(entry.relativePath)
        var info = stat()
        #expect(lstat(path.path, &info) == 0)
        #expect(entry.device == UInt64(info.st_dev) && entry.inode == info.st_ino)
        if entry.directory { #expect(entry.digest == nil) }
        else { #expect(try entry.digest == legacySnapshotDigest(path).0) }
    }
    // Later cleanup must inspect again; the combined initial pass is not reusable
    // authority for a changed file or another stage of the uninstall workflow.
    let modified = resources.appendingPathComponent("a.txt")
    try Data("later change".utf8).write(to: modified)
    #expect(throws: BackendFailure.self) { try UninstallFiles.preflightRemoval(snapshot.tree) }
    #expect(try Data(contentsOf: modified) == Data("later change".utf8))
}

@Test func uninstallSnapshotRejectsMissingSymlinkAndNonregularFixturesWithoutRemovingAnything() throws {
    let root = try snapshotFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let missing = root.appendingPathComponent("missing")
    #expect(throws: (any Error).self) { try UninstallFiles.treeDigest(missing) }
    #expect(throws: (any Error).self) { try UninstallFiles.captureTree(missing) }
    let outside = root.appendingPathComponent("outside.txt")
    let original = Data("unrelated fixture".utf8)
    try original.write(to: outside)
    let directory = root.appendingPathComponent("unsafe")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let link = directory.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
    #expect(throws: BackendFailure.self) { try UninstallFiles.treeDigest(directory) }
    #expect(throws: BackendFailure.self) { try UninstallFiles.captureTree(directory) }
    try FileManager.default.removeItem(at: link)
    let fifo = directory.appendingPathComponent("fifo")
    #expect(mkfifo(fifo.path, 0o600) == 0)
    #expect(throws: BackendFailure.self) { try UninstallFiles.treeDigest(directory) }
    #expect(throws: BackendFailure.self) { try UninstallFiles.captureTree(directory) }
    #expect(try UninstallFiles.entryExists(fifo))
    #expect(try Data(contentsOf: outside) == original)
}
