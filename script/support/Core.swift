import Foundation
import CryptoKit

struct ToolFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}
let fm = FileManager.default
let bundleID = "local.frank.phonto.manager"

func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw ToolFailure(message) }
}

@discardableResult
func run(_ executable: String, _ arguments: [String], optional: Bool = false) throws -> String {
    let process = Process(), output = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = output
    process.standardError = optional ? FileHandle.nullDevice : FileHandle.standardError
    process.standardInput = FileHandle.nullDevice
    try process.run()
    // Drain before waiting: source inventories can exceed a pipe's capacity.
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    if process.terminationStatus != 0 {
        if optional { return "" }
        throw ToolFailure("\(URL(fileURLWithPath: executable).lastPathComponent) exited with \(process.terminationStatus)")
    }
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
}

func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
func jsonData(_ object: Any) throws -> Data {
    try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
}
func writeJSON(_ object: Any, _ path: URL) throws {
    try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
    try jsonData(object).write(to: path, options: .atomic)
}
func readJSON(_ path: URL) throws -> [String: Any] {
    guard let value = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any] else {
        throw ToolFailure("Invalid JSON object: \(path.path)")
    }
    return value
}
func plist(_ path: URL) throws -> [String: Any] {
    guard let value = try PropertyListSerialization.propertyList(from: Data(contentsOf: path), format: nil) as? [String: Any] else {
        throw ToolFailure("Invalid property list: \(path.path)")
    }
    return value
}
func string(_ object: [String: Any], _ key: String) throws -> String {
    guard let value = object[key] as? String, !value.isEmpty else { throw ToolFailure("Missing \(key)") }
    return value
}
func stamp() -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
    return formatter.string(from: Date())
}
func exists(_ path: URL) -> Bool { fm.fileExists(atPath: path.path) }

func fileRecord(_ path: URL) throws -> [String: Any] {
    let attributes = try fm.attributesOfItem(atPath: path.path)
    try require(attributes[.type] as? FileAttributeType == .typeRegular, "Not a regular source/payload file: \(path.path)")
    let bytes = try Data(contentsOf: path, options: .mappedIfSafe)
    return ["sha256": sha(bytes), "size": bytes.count, "mode": (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0]
}
func files(_ root: URL) throws -> [URL] {
    var error: Error?
    guard let iterator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], errorHandler: { _, e in error = e; return false }) else {
        throw ToolFailure("Cannot enumerate \(root.path)")
    }
    var result: [URL] = []
    for case let path as URL in iterator {
        let values = try path.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        try require(values.isSymbolicLink != true, "Source/payload symlink requires explicit review: \(path.path)")
        if values.isRegularFile == true { result.append(path) }
    }
    if let error { throw error }
    return result.sorted { $0.path < $1.path }
}
func relative(_ path: URL, to root: URL) throws -> String {
    let prefix = root.standardizedFileURL.path + "/"
    try require(path.standardizedFileURL.path.hasPrefix(prefix), "Path escapes root")
    return String(path.standardizedFileURL.path.dropFirst(prefix.count))
}
func treeRecords(_ root: URL, excluding: (String) -> Bool = { _ in false }) throws -> [String: Any] {
    var records: [String: Any] = [:]
    for path in try files(root) {
        let name = try relative(path, to: root)
        if !excluding(name) { records[name] = try fileRecord(path) }
    }
    return records
}
func treeHash(_ root: URL) throws -> String { sha(try jsonData(treeRecords(root))) }

func copyApp(_ source: URL, _ destination: URL) throws {
    try require(!exists(destination), "Destination already exists: \(destination.path)")
    try run("/usr/bin/ditto", [source.path, destination.path])
}
func signApp(_ app: URL) throws {
    try run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
}
