import Foundation

// An explicit allow-list includes untracked implementation files while excluding
// originals, transaction backups, logs, credentials, and build caches.
private let sourceFiles = ["Cargo.toml", "Cargo.lock", "LICENSE", "NOTICE", "THIRD_PARTY_NOTICES.md", ".gitattributes", "README.md", "README.zh-CN.md", "CONTRIBUTING.md", "AGENTS.md", "MAINTENANCE.md", ".gitignore", ".cargo/config.toml", ".codex/environments/environment.toml", "macos/PhontoApp/Package.swift", "macos/PhontoApp/Info.plist", "macos/PhontoApp/Uninstaller-Info.plist"]
private let sourceDirectories = ["src", "script", "docs", "tests", "licenses", "vendor", "macos/PhontoApp/Sources", "macos/PhontoApp/Tests", "macos/PhontoApp/Artwork"]

func sourceRecords(_ root: URL) throws -> [String: Any] {
    var paths = Set<URL>()
    for name in sourceFiles where exists(root.appendingPathComponent(name)) { paths.insert(root.appendingPathComponent(name)) }
    for name in sourceDirectories where exists(root.appendingPathComponent(name)) {
        paths.formUnion(try files(root.appendingPathComponent(name)))
    }
    var records: [String: Any] = [:]
    let forbidden = Set([".git", ".build", ".swiftpm", ".DS_Store"])
    for path in paths.sorted(by: { $0.path < $1.path }) {
        let name = try relative(path, to: root)
        // Cargo's preserved public source snapshot is complete, including its
        // own test fixtures. Do not filter legitimate dependency source paths.
        if name.hasPrefix("vendor/") { records[name] = try fileRecord(path); continue }
        let components = Set(name.split(separator: "/").map(String.init))
        if !components.isDisjoint(with: forbidden) { continue }
        let leaf = path.lastPathComponent.lowercased()
        try require(!leaf.hasPrefix(".env") && !["p12", "pfx", "pem", "key", "mobileprovision"].contains(path.pathExtension.lowercased()), "Potential credential in source allow-list: \(name)")
        if ["mp4", "mov", "m4v", "heic"].contains(path.pathExtension.lowercased()) {
            try require(name.hasPrefix("vendor/") || name.hasPrefix("tests/fixtures/") || name.hasPrefix("macos/PhontoApp/Tests/"), "Private media must not enter source archive: \(name)")
        }
        records[name] = try fileRecord(path)
    }
    return records
}

func sourceManifest(_ root: URL) throws -> [String: Any] {
    let records = try sourceRecords(root)
    let info = try plist(root.appendingPathComponent("macos/PhontoApp/Info.plist"))
    var git: [String: Any] = [:]
    if exists(root.appendingPathComponent(".git")) {
        git["commit"] = try run("/usr/bin/git", ["-C", root.path, "rev-parse", "HEAD"])
        git["branch"] = try run("/usr/bin/git", ["-C", root.path, "branch", "--show-current"])
        let status = try run("/usr/bin/git", ["-C", root.path, "status", "--porcelain=v1", "--untracked-files=all"])
        // This is an audit artifact, not an implicit git add or commit.
        git["pending_changes"] = status.split(separator: "\n").filter { line in
            let path = String(line.dropFirst(3)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            return sourceFiles.contains(path) || sourceDirectories.contains(where: { path.hasPrefix($0 + "/") }) || path.hasPrefix(".github/") || path.hasPrefix("flake.") || path == "mac-example.gif"
        }.map(String.init)
    } else if exists(root.appendingPathComponent("SOURCE_MANIFEST.json")) {
        git = (try readJSON(root.appendingPathComponent("SOURCE_MANIFEST.json")))["git"] as? [String: Any] ?? [:]
    }
    return ["format_version": 1, "app_version": try string(info, "CFBundleShortVersionString"), "app_build": try string(info, "CFBundleVersion"), "source_sha256": sha(try jsonData(records)), "files": records, "git": git]
}

func archiveSource(_ root: URL, outputDirectory: URL) throws {
    let manifest = try sourceManifest(root)
    let fingerprint = try string(manifest, "source_sha256")
    let version = try string(manifest, "app_version")
    let destination = outputDirectory.appendingPathComponent("\(stamp())-\(fingerprint.prefix(12))")
    try require(!exists(destination), "Snapshot already exists")
    try fm.createDirectory(at: destination, withIntermediateDirectories: true)
    let stage = fm.temporaryDirectory.appendingPathComponent("phonto-source-\(UUID().uuidString)")
    try fm.createDirectory(at: stage, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: stage) }
    let sourceRoot = stage.appendingPathComponent("Phonto-\(version)")
    try fm.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
    guard let records = manifest["files"] as? [String: Any] else { throw ToolFailure("Missing source inventory") }
    for name in records.keys.sorted() {
        let target = sourceRoot.appendingPathComponent(name)
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: root.appendingPathComponent(name), to: target)
    }
    try require(try string(sourceManifest(root), "source_sha256") == fingerprint, "Sources changed while copying snapshot")
    try require(sha(try jsonData(sourceRecords(sourceRoot))) == fingerprint, "Snapshot content verification failed")
    try writeJSON(manifest, sourceRoot.appendingPathComponent("SOURCE_MANIFEST.json"))
    try writeJSON(manifest, destination.appendingPathComponent("SOURCE_MANIFEST.json"))
    let pending = ((manifest["git"] as? [String: Any])?["pending_changes"] as? [String] ?? []).joined(separator: "\n")
    try Data((pending + "\n").utf8).write(to: destination.appendingPathComponent("PENDING_CHANGES.txt"))
    let archive = destination.appendingPathComponent("Phonto-\(version)-source.tar.gz")
    // Portable source archives exclude macOS extended attributes/AppleDouble.
    try run("/usr/bin/env", ["COPYFILE_DISABLE=1", "/usr/bin/tar", "--no-xattrs", "--no-acls", "--no-fflags", "--no-mac-metadata", "-czf", archive.path, "-C", stage.path, sourceRoot.lastPathComponent])
    if exists(root.appendingPathComponent(".git")) {
        try run("/usr/bin/git", ["-C", root.path, "bundle", "create", destination.appendingPathComponent("history.bundle").path, "--all"])
    }
    try writeJSON(["archive": archive.lastPathComponent, "sha256": sha(Data(contentsOf: archive)), "source_sha256": fingerprint], destination.appendingPathComponent("CHECKSUMS.json"))
    print(destination.path)
}
