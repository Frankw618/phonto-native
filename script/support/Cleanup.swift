import Foundation

private let obsoleteArtifacts = [
    "dist/previous", "dist/stages", "dist/release-preparation", "dist/qa", "dist/icon-previews",
    "dist/validation", "dist/snapshots", "dist/maintenance-baseline", "dist/pre-open-source",
    "dist/history-reset", "dist/publication", "dist/build-info.txt", "dist/retired-global-cli-link.json",
    "target/debug", "target/release", "target/swift-hosting-regression", "target/swift-native-controls",
    "target/swift-storage-tests", "target/quality-tools", "target/plan-swift-module-cache",
    "target/protection-audit", "target/swift-maint-tests", "macos/PhontoApp/.build"
]
private func cleanupReusableCaches() throws -> [String] {
    let machine = try run("/usr/bin/uname", ["-m"])
    guard let target = ["arm64": "aarch64-apple-darwin", "x86_64": "x86_64-apple-darwin"][machine] else {
        throw ToolFailure("Unrecognized host architecture; refusing cache cleanup")
    }
    return ["target/" + target, "target/swift-gui", "target/swift-tests", "target/icon-module-cache"]
}
private let cacheBudget: UInt64 = 2 * 1024 * 1024 * 1024

private struct CleanupItem: Equatable {
    let name: String
    let bytes: UInt64
    let fingerprint: String
}
private struct CleanupPlan: Equatable {
    var remove: [CleanupItem] = []
    var keep: [String] = []
    var guards: [String] = []
}

// lstat-based metadata and enumeration never follow links inside a candidate.
// Candidate roots and ancestors must be real directories/files, not symlinks.
private func cleanupPath(_ root: URL, _ name: String) throws -> URL {
    try require(!name.isEmpty && !name.hasPrefix("/") && !name.split(separator: "/").contains(".."), "Invalid cleanup path")
    var path = root
    for part in name.split(separator: "/") {
        path.appendPathComponent(String(part))
        if let attr = try? fm.attributesOfItem(atPath: path.path) {
            try require(attr[.type] as? FileAttributeType != .typeSymbolicLink, "Refusing symlink cleanup path: \(name)")
        }
    }
    return path
}
private func cleanupItem(_ root: URL, _ name: String) throws -> CleanupItem {
    let path = try cleanupPath(root, name)
    var paths = [path]
    if try fm.attributesOfItem(atPath: path.path)[.type] as? FileAttributeType == .typeDirectory {
        var failure: Error?
        guard let iterator = fm.enumerator(at: path, includingPropertiesForKeys: nil,
            errorHandler: { _, error in failure = error; return false }) else { throw ToolFailure("Cannot inspect \(name)") }
        for case let child as URL in iterator { paths.append(child) }
        if let failure { throw failure }
    }
    var bytes: UInt64 = 0, records: [String] = []
    for child in paths.sorted(by: { $0.path < $1.path }) {
        let attr = try fm.attributesOfItem(atPath: child.path)
        let type = attr[.type] as? FileAttributeType
        let size = (attr[.size] as? NSNumber)?.uint64Value ?? 0
        if type == .typeRegular { bytes += size }
        let modified = (attr[.modificationDate] as? Date)?.timeIntervalSince1970.bitPattern ?? 0
        records.append("\(child.path.dropFirst(root.path.count))|\(type?.rawValue ?? "")|\(size)|\(attr[.systemFileNumber] ?? "")|\(modified)|\(attr[.posixPermissions] ?? "")")
    }
    return CleanupItem(name: name, bytes: bytes, fingerprint: sha(Data(records.joined(separator: "\n").utf8)))
}
private func cleanupChildren(_ root: URL, _ name: String) throws -> [String] {
    let path = try cleanupPath(root, name)
    return exists(path) ? try fm.contentsOfDirectory(atPath: path.path).sorted() : []
}
private func numericVersion(_ name: String) -> Bool { name.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil }
private func installRecordID(_ name: String) -> Bool { name.range(of: #"^[0-9]{8}T[0-9]{6}Z-[0-9A-Fa-f-]{36}$"#, options: .regularExpression) != nil }

private func cleanupPlan(_ root: URL, budget: UInt64 = cacheBudget) throws -> CleanupPlan {
    let actualRoot = try run("/usr/bin/git", ["-C", root.path, "rev-parse", "--show-toplevel"])
    try require(URL(fileURLWithPath: actualRoot).resolvingSymlinksInPath().path == root.path, "Cleanup requires the repository root")
    let tracked = try run("/usr/bin/git", ["-C", root.path, "ls-files", "-z"]).split(separator: "\0").map(String.init)
    var plan = CleanupPlan()
    func preserve(_ name: String, _ reason: String) { plan.keep.append("\(name) (\(reason))") }
    func add(_ name: String) throws {
        let path = try cleanupPath(root, name)
        guard exists(path) else { return }
        if tracked.contains(where: { $0 == name || $0.hasPrefix(name + "/") }) { preserve(name, "contains tracked files"); return }
        plan.remove.append(try cleanupItem(root, name))
    }
    for name in obsoleteArtifacts { try add(name) }
    for name in try cleanupChildren(root, "dist") where name == "parity-test-original.txt" || (name.hasPrefix("parity-") && name.hasSuffix(".log")) {
        try add("dist/" + name)
    }
    let info = try plist(root.appendingPathComponent("macos/PhontoApp/Info.plist"))
    let version = try string(info, "CFBundleShortVersionString")
    try require(numericVersion(version), "Unrecognized current release version")
    let versions = try cleanupChildren(root, "dist/releases").filter(numericVersion)
    let previous = versions.filter { $0.compare(version, options: .numeric) == .orderedAscending }.sorted { $0.compare($1, options: .numeric) == .orderedDescending }.first
    for value in versions {
        if value == version || value == previous || value.compare(version, options: .numeric) == .orderedDescending {
            preserve("dist/releases/" + value, value == previous ? "previous release" : "current or newer release")
        } else { try add("dist/releases/" + value) }
    }
    for name in ["dist/Phonto.app", "dist/Phonto.app.manifest.json", "target/maintenance-tools"] {
        if exists(try cleanupPath(root, name)) { preserve(name, "current candidate or active maintenance helper") }
    }
    let backups = "dist/install-backups"
    if exists(try cleanupPath(root, backups)) {
        let marker = try readJSON(cleanupPath(root, backups + "/.phonto-install-history.json"))
        try require(marker["bundle_identifier"] as? String == bundleID && marker["format_version"] as? Int == 1, "Unrecognized installation history")
        let latest = try readJSON(cleanupPath(root, backups + "/latest.json"))
        let id = try string(latest, "id"), targetName = try string(latest, "target")
        try require(latest["format_version"] as? Int == 1 && installRecordID(id), "Invalid latest installation receipt")
        let target = URL(fileURLWithPath: targetName).standardizedFileURL
        try require(targetName.hasPrefix("/") && target.path == targetName && target.lastPathComponent == "Phonto.app", "Unrecognized installation target")
        try require(target.resolvingSymlinksInPath().path == target.path, "Installed app path contains a symlink")
        let recorded = try readJSON(cleanupPath(root, backups + "/" + id + "/receipt.json"))
        try require(try jsonData(recorded) == jsonData(latest), "Latest receipt differs from its installation record")
        let after = try treeHash(target)
        try require(after == string(latest, "after_sha256"), "Installed app changed; refusing cleanup of installation history")
        plan.guards += [sha(try jsonData(marker)), sha(try jsonData(latest)), after]
        if let before = latest["before_sha256"] as? String {
            let saved = try cleanupPath(root, backups + "/" + id + "/previous.app")
            let savedHash = try treeHash(saved)
            try require(savedHash == before, "Latest rollback backup changed; refusing cleanup")
            plan.guards.append(savedHash)
        }
        preserve(backups + "/" + id, "verified latest installation and rollback")
        preserve(backups + "/latest.json + .phonto-install-history.json", "installation receipt and marker")
        for child in try cleanupChildren(root, backups) where child != id && installRecordID(child) { try add(backups + "/" + child) }
    }
    let logs = try cleanupChildren(root, "dist/logs").filter { $0.hasSuffix(".log") }.map { "dist/logs/" + $0 }
    let sortedLogs = try logs.map { name -> (String, Date) in
        let path = try cleanupPath(root, name)
        return (name, try fm.attributesOfItem(atPath: path.path)[.modificationDate] as? Date ?? .distantPast)
    }.sorted { $0.1 == $1.1 ? $0.0 > $1.0 : $0.1 > $1.1 }
    for (index, value) in sortedLogs.enumerated() {
        if index < 10 { preserve(value.0, "recent log") } else { try add(value.0) }
    }
    var caches: [CleanupItem] = []
    for name in try cleanupReusableCaches() where exists(try cleanupPath(root, name)) { caches.append(try cleanupItem(root, name)) }
    caches.sort { $0.bytes == $1.bytes ? $0.name < $1.name : $0.bytes > $1.bytes }
    let protectedName = "target/maintenance-tools"
    let protectedBytes = exists(try cleanupPath(root, protectedName)) ? try cleanupItem(root, protectedName).bytes : 0
    var cacheBytes = caches.reduce(protectedBytes) { $0 + $1.bytes }
    for item in caches {
        if cacheBytes > budget {
            try add(item.name)
            if plan.remove.contains(item) { cacheBytes -= item.bytes }
        } else { preserve(item.name, "reusable cache") }
    }
    if cacheBytes > budget { preserve("target", "protected or tracked caches exceed \(budget) byte budget; \(cacheBytes) bytes retained") }
    plan.remove.sort { $0.name < $1.name }; plan.keep.sort()
    return plan
}

private func cleanupIdle() throws {
    let processes = try run("/bin/ps", ["-axo", "pid=,comm="])
    let blocked = Set(["PhontoManager", "phonto", "cargo", "rustc", "swift", "swiftc", "swift-frontend", "swift-build", "swift-test", "xctest", "xcodebuild", "ffmpeg", "actool"])
    for line in processes.split(separator: "\n") {
        let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard fields.count == 2, Int32(fields[0]) != getpid() else { continue }
        let name = URL(fileURLWithPath: String(fields[1])).lastPathComponent
        if blocked.contains(name) || name == "phonto-maintenance" || name.hasSuffix(".xctest") || name.hasSuffix("PackageTests") {
            throw ToolFailure("App/build/test process \(name) (PID \(fields[0])) is running; finish and quit it before cleanup")
        }
    }
}
private func applyCleanup(_ root: URL, plan: CleanupPlan, budget: UInt64 = cacheBudget, checkIdle: Bool = true) throws {
    if checkIdle { try cleanupIdle() }
    try require(try cleanupPlan(root, budget: budget) == plan, "Cleanup plan changed; preview again")
    for item in plan.remove {
        try require(try cleanupItem(root, item.name) == item, "Artifact changed before deletion: \(item.name)")
        let tracked = try run("/usr/bin/git", ["-C", root.path, "ls-files", "-z", "--", item.name])
        try require(tracked.isEmpty, "Artifact became tracked: \(item.name)")
        try fm.removeItem(at: cleanupPath(root, item.name))
    }
}
private func cleanupScopeBytes(_ root: URL) throws -> UInt64 {
    var bytes: UInt64 = 0
    for name in ["dist", "target", "macos/PhontoApp/.build"] where exists(try cleanupPath(root, name)) {
        bytes += try cleanupItem(root, name).bytes
    }
    return bytes
}
func cleanupRepository(_ input: URL, apply: Bool) throws {
    try require(input.resolvingSymlinksInPath().path == input.path, "Repository root must not contain symlinks")
    let plan = try cleanupPlan(input)
    let bytes = plan.remove.reduce(UInt64(0)) { $0 + $1.bytes }
    print(apply ? "APPLY recognized artifact cleanup" : "DRY RUN: no repository files changed")
    for item in plan.remove { print("REMOVE \(item.name)  \(item.bytes) bytes") }
    for name in plan.keep { print("KEEP \(name)") }
    print("Unknown paths and tracked files are preserved. Planned removal: \(bytes) logical bytes.")
    if apply {
        let reportName = "dist/cleanup-report.json"
        let report = try cleanupPath(input, reportName)
        try require(try run("/usr/bin/git", ["-C", input.path, "ls-files", "-z", "--", reportName]).isEmpty, "Cleanup report path is tracked")
        let before = try cleanupScopeBytes(input)
        try applyCleanup(input, plan: plan)
        let after = try cleanupScopeBytes(input)
        try writeJSON(["format_version": 1, "completed_at": stamp(), "scope": ["dist", "target", "macos/PhontoApp/.build"],
                       "before_logical_bytes": before, "after_logical_bytes": after,
                       "removed": plan.remove.map { ["path": $0.name, "logical_bytes": $0.bytes] as [String: Any] },
                       "retained": plan.keep], report)
        print("Removed \(plan.remove.count) artifacts; scoped size \(before) -> \(after) logical bytes (before report write).")
        print("Latest report: \(reportName)")
    }
}

func cleanupSelfTest() throws {
    let temporary = fm.temporaryDirectory.appendingPathComponent("phonto-cleanup-test-\(UUID().uuidString)").resolvingSymlinksInPath()
    let fixture = temporary.appendingPathComponent("repository")
    let outside = temporary.appendingPathComponent("outside")
    try fm.createDirectory(at: fixture, withIntermediateDirectories: true)
    try fm.createDirectory(at: outside, withIntermediateDirectories: true)
    try Data("keep".utf8).write(to: outside.appendingPathComponent("keep"))
    defer { try? fm.removeItem(at: temporary) }
    func put(_ name: String, _ text: String = "fixture") throws {
        let path = fixture.appendingPathComponent(name)
        try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: path)
    }
    func refused(_ operation: () throws -> Void) throws {
        var failed = false
        do { try operation() } catch { failed = true }
        try require(failed, "Cleanup fixture unexpectedly accepted unsafe state")
    }
    try run("/usr/bin/git", ["init", "--quiet", fixture.path])
    try put("macos/PhontoApp/Info.plist", "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>CFBundleShortVersionString</key><string>0.8.1</string></dict></plist>")
    for name in ["dist/releases/0.7.9/old", "dist/releases/0.8.0/previous", "dist/releases/0.8.1/current", "dist/releases/notes/keep", "dist/Phonto.app/current", "dist/Phonto.app.manifest.json", "dist/unknown/keep", "target/debug/tracked.rs", "target/release/old", "target/swift-gui/cache", "target/maintenance-tools/helper"] { try put(name) }
    for i in 0..<12 { try put("dist/logs/\(i).log") }
    try run("/usr/bin/git", ["-C", fixture.path, "add", "target/debug/tracked.rs"])
    let id = "20000101T000000Z-11111111-1111-4111-8111-111111111111"
    let oldID = "19990101T000000Z-22222222-2222-4222-8222-222222222222"
    let backups = fixture.appendingPathComponent("dist/install-backups")
    let installed = fixture.appendingPathComponent("Applications/Phonto.app")
    let saved = backups.appendingPathComponent(id + "/previous.app")
    try put("Applications/Phonto.app/payload", "installed")
    try put("dist/install-backups/\(id)/previous.app/payload", "previous")
    try put("dist/install-backups/\(oldID)/old", "older")
    let receipt: [String: Any] = ["format_version": 1, "id": id, "target": installed.path,
                                "after_sha256": try treeHash(installed), "before_sha256": try treeHash(saved)]
    try writeJSON(["format_version": 1, "bundle_identifier": bundleID], backups.appendingPathComponent(".phonto-install-history.json"))
    try writeJSON(receipt, backups.appendingPathComponent("latest.json"))
    try writeJSON(receipt, backups.appendingPathComponent(id + "/receipt.json"))
    let baseline = try treeHash(fixture)
    let initialPlan = try cleanupPlan(fixture)
    try require(try treeHash(fixture) == baseline, "Dry-run mutated fixture files")
    try require(initialPlan.remove.contains { $0.name == "dist/releases/0.7.9" }, "Old release not selected")
    try require(!initialPlan.remove.contains { $0.name == "target/debug" }, "Tracked source was selected")
    let cachePlan = try cleanupPlan(fixture, budget: 0)
    try require(cachePlan.remove.contains { $0.name == "target/swift-gui" } && !cachePlan.remove.contains { $0.name == "target/maintenance-tools" }, "Cache budget or maintenance helper retention failed")
    try put("dist/install-backups/\(id)/previous.app/payload", "changed")
    try refused { try applyCleanup(fixture, plan: initialPlan, checkIdle: false) }
    try require(exists(fixture.appendingPathComponent("target/release/old")), "Refusal deleted an artifact")
    try put("dist/install-backups/\(id)/previous.app/payload", "previous")
    try put("target/release/old", "artifact changed after preview")
    try refused { try applyCleanup(fixture, plan: initialPlan, checkIdle: false) }
    try require(exists(fixture.appendingPathComponent("target/release/old")), "Artifact-change refusal deleted the changed file")
    try fm.createSymbolicLink(atPath: fixture.appendingPathComponent("dist/qa").path, withDestinationPath: fixture.appendingPathComponent("dist/unknown").path)
    try refused { _ = try cleanupPlan(fixture) }
    try fm.removeItem(at: fixture.appendingPathComponent("dist/qa"))
    // Nested links are removed as links, never traversed into the retained target.
    try fm.createSymbolicLink(atPath: fixture.appendingPathComponent("target/release/outside-link").path, withDestinationPath: outside.path)
    try refused { _ = try cleanupPath(fixture, "../escape") }
    let plan = try cleanupPlan(fixture)
    try applyCleanup(fixture, plan: plan, checkIdle: false)
    for name in ["dist/releases/0.8.0/previous", "dist/releases/0.8.1/current", "dist/releases/notes/keep", "dist/Phonto.app/current", "dist/unknown/keep", "target/debug/tracked.rs", "dist/install-backups/\(id)/previous.app/payload", "dist/install-backups/latest.json"] {
        try require(exists(fixture.appendingPathComponent(name)), "Cleanup removed retained fixture: \(name)")
    }
    try require(!exists(fixture.appendingPathComponent("target/release")) && !exists(backups.appendingPathComponent(oldID)), "Cleanup did not remove obsolete fixture")
    try require(try cleanupChildren(fixture, "dist/logs").count == 10, "Recent log retention failed")
    try require(exists(outside.appendingPathComponent("keep")), "Nested symlink deletion followed an outside target")
    let linkedRoot = temporary.appendingPathComponent("linked-repository")
    try fm.createSymbolicLink(atPath: linkedRoot.path, withDestinationPath: fixture.path)
    try refused { try cleanupRepository(linkedRoot, apply: false) }
    print("Cleanup fixtures passed: immutable preview, releases/receipt/log retention, tracked and unknown preservation, budget, symlinks, traversal, backup/artifact-change refusal")
}
