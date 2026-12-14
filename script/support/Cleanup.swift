import Foundation
import Darwin

private let obsoleteArtifacts = [
    // Source/history/QA/stage directories require inventory review. A name
    // alone cannot establish that their contents are obsolete or reproducible.
    "dist/phonto", "dist/build-manifest.json", "dist/.DS_Store", "target/.DS_Store",
    "target/debug", "target/release", "target/swift-hosting-regression", "target/swift-native-controls",
    "target/swift-storage-tests", "target/quality-tools", "target/plan-swift-module-cache",
    "target/protection-audit", "target/swift-maint-tests", "target/swift-automation-lifecycle-tests",
    "target/swift-automation-core", "target/swift-automation-integration", "target/swift-automation-executor", "macos/PhontoApp/.build"
]
private func cleanupReusableCaches() throws -> [String] {
    let machine = try run("/usr/bin/uname", ["-m"])
    guard let target = ["arm64": "aarch64-apple-darwin", "x86_64": "x86_64-apple-darwin"][machine] else {
        throw ToolFailure("Unrecognized host architecture; refusing cache cleanup")
    }
    return ["target/" + target, "target/swift-gui", "target/swift-tests",
            "target/icon-module-cache", "target/localization-check-cache"]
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
    var review: [CleanupItem] = []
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
        var status = stat()
        try require(lstat(child.path, &status) == 0, "Cannot inspect cleanup change time: \(name)")
        records.append("\(child.path.dropFirst(root.path.count))|\(type?.rawValue ?? "")|\(size)|\(attr[.systemFileNumber] ?? "")|\(modified)|\(attr[.posixPermissions] ?? "")|\(status.st_ctimespec.tv_sec)|\(status.st_ctimespec.tv_nsec)")
    }
    return CleanupItem(name: name, bytes: bytes, fingerprint: sha(Data(records.joined(separator: "\n").utf8)))
}
private func cleanupChildren(_ root: URL, _ name: String) throws -> [String] {
    let path = try cleanupPath(root, name)
    return exists(path) ? try fm.contentsOfDirectory(atPath: path.path).sorted() : []
}
private func numericVersion(_ name: String) -> Bool { name.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil }
private func installRecordID(_ name: String) -> Bool { name.range(of: #"^[0-9]{8}T[0-9]{6}Z-[0-9A-Fa-f-]{36}$"#, options: .regularExpression) != nil }
private func cleanupReceiptIsRecognized(_ receipt: [String: Any], id: String) -> Bool {
    guard receipt["format_version"] as? Int == 1, receipt["id"] as? String == id,
          let target = receipt["target"] as? String, target.hasPrefix("/"),
          URL(fileURLWithPath: target).standardizedFileURL.path == target,
          URL(fileURLWithPath: target).lastPathComponent == "Phonto.app",
          let after = receipt["after_sha256"] as? String,
          after.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { return false }
    if let before = receipt["before_sha256"] {
        guard let before = before as? String,
              before.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { return false }
    }
    return true
}

private func cleanupPlan(_ root: URL, budget: UInt64 = cacheBudget) throws -> CleanupPlan {
    let actualRoot = try run("/usr/bin/git", ["-C", root.path, "rev-parse", "--show-toplevel"])
    try require(URL(fileURLWithPath: actualRoot).resolvingSymlinksInPath().path == root.path, "Cleanup requires the repository root")
    let tracked = try run("/usr/bin/git", ["-C", root.path, "ls-files", "-z"]).split(separator: "\0").map(String.init)
    var plan = CleanupPlan()
    var reviewCandidates: Set<String> = []
    func preserve(_ name: String, _ reason: String) { plan.keep.append("\(name) (\(reason))") }
    func typeOf(_ name: String) throws -> FileAttributeType? {
        try fm.attributesOfItem(atPath: cleanupPath(root, name).path)[.type] as? FileAttributeType
    }
    func add(_ name: String) throws {
        let path = try cleanupPath(root, name)
        guard exists(path) else { return }
        if tracked.contains(where: { $0 == name || $0.hasPrefix(name + "/") }) { preserve(name, "contains tracked files"); return }
        plan.remove.append(try cleanupItem(root, name))
    }
    for name in obsoleteArtifacts { try add(name) }
    let info = try plist(root.appendingPathComponent("macos/PhontoApp/Info.plist"))
    let version = try string(info, "CFBundleShortVersionString")
    try require(numericVersion(version), "Unrecognized current candidate version")
    var versions: [String] = []
    for child in try cleanupChildren(root, "dist/releases") {
        let name = "dist/releases/" + child
        if numericVersion(child), try typeOf(name) == .typeDirectory { versions.append(child) }
        else { reviewCandidates.insert(name) }
    }
    // An unreleased candidate does not consume a release-retention slot.
    let retainedReleases = Array(versions.filter { $0.compare(version, options: .numeric) != .orderedDescending }
        .sorted { $0.compare($1, options: .numeric) == .orderedDescending }.prefix(2))
    for value in versions {
        if retainedReleases.contains(value) {
            preserve("dist/releases/" + value, value == retainedReleases.first ? "current release" : "previous release")
        } else if value.compare(version, options: .numeric) == .orderedDescending {
            reviewCandidates.insert("dist/releases/" + value)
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
        func retainsAutomationSettings(_ recordID: String, receipt: [String: Any]) throws -> Bool {
            let settings = try cleanupPath(root, backups + "/" + recordID + "/automation-state")
            guard receipt["retired_automation"] != nil || exists(settings) else { return false }
            try require(receipt["format_version"] as? Int == 1 && receipt["id"] as? String == recordID,
                        "Unrecognized receipt for retired automation settings; preserving installation history")
            guard let retirement = receipt["retired_automation"] as? [String: Any] else {
                throw ToolFailure("Retired automation settings have no matching receipt; preserving installation history")
            }
            try require(retirement["path"] as? String == "automation-state", "Unexpected retired automation backup path")
            let settingsHash = try treeHash(settings)
            try require(settingsHash == string(retirement, "sha256"), "Retired automation settings changed; preserving installation history")
            plan.guards += [sha(try jsonData(receipt)), settingsHash]
            return true
        }
        _ = try retainsAutomationSettings(id, receipt: recorded)
        preserve(backups + "/" + id, "verified latest installation and rollback")
        preserve(backups + "/latest.json + .phonto-install-history.json", "installation receipt and marker")
        let controls = Set([id, "latest.json", ".phonto-install-history.json"])
        for child in try cleanupChildren(root, backups) where !controls.contains(child) {
            let name = backups + "/" + child
            guard installRecordID(child), try typeOf(name) == .typeDirectory else {
                reviewCandidates.insert(name); continue
            }
            let receiptPath = try cleanupPath(root, name + "/receipt.json")
            let receipt: [String: Any]
            do { receipt = exists(receiptPath) ? try readJSON(receiptPath) : [:] }
            catch {
                // A malformed historical record cannot make saved settings or
                // the rest of its directory disposable merely by its name.
                let settings = try cleanupPath(root, name + "/automation-state")
                try require(!exists(settings), "Retired automation settings have an unreadable receipt; preserving installation history")
                reviewCandidates.insert(name); continue
            }
            if try retainsAutomationSettings(child, receipt: receipt) {
                preserve(name, "retired automation settings; explicit discard required")
            } else if cleanupReceiptIsRecognized(receipt, id: child) { try add(name) }
            else { reviewCandidates.insert(name) }
        }
    }
    var logs: [String] = []
    for child in try cleanupChildren(root, "dist/logs") {
        let name = "dist/logs/" + child
        if child.hasSuffix(".log"), try typeOf(name) == .typeRegular { logs.append(name) }
        else { reviewCandidates.insert(name) }
    }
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
    // Unknown artifacts are an outstanding review, not evidence of a clean
    // repository. A reviewed retention expires when the tree changes.
    let reviewPath = try cleanupPath(root, "dist/retention-review.json")
    var retained: [String: [String: String]] = [:]
    if exists(reviewPath) {
        let review = try readJSON(reviewPath)
        try require(review["format_version"] as? Int == 1,
                    "Unrecognized artifact retention review")
        guard let entries = review["retained"] as? [String: [String: String]] else {
            throw ToolFailure("Artifact retention review needs a retained map")
        }
        for (name, record) in entries {
            let parts = name.split(separator: "/").map(String.init)
            try require(parts.count >= 2 && ["dist", "target"].contains(parts[0]) &&
                        !parts.contains(where: { [".", ".."].contains($0) }) &&
                        !name.contains("\0") && parts.joined(separator: "/") == name,
                        "Invalid retention review path")
            try require(record["reason"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false &&
                        record["fingerprint"]?.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
                        "Retention review needs a reason and current fingerprint")
        }
        retained = entries
    }
    var managed = Set(["Phonto.app", "Phonto.app.manifest.json", "cleanup-report.json",
        "validation-summary.json", "retention-review.json", "releases", "install-backups", "logs"].map { "dist/" + $0 })
    managed.formUnion(try cleanupReusableCaches())
    managed.formUnion(["target/maintenance-tools", "target/.rustc_info.json", "target/CACHEDIR.TAG"])
    let children = try ["dist", "target"].flatMap { parent in
        try cleanupChildren(root, parent).map { parent + "/" + $0 }
    }
    for name in children where !managed.contains(name) && !obsoleteArtifacts.contains(name) {
        guard !plan.remove.contains(where: { $0.name == name }) else { continue }
        reviewCandidates.insert(name)
    }
    // Only paths observed above are inspected. The retention file cannot
    // introduce a traversal or turn an unrecognized path into a removal.
    for name in reviewCandidates.sorted() {
        let item = try cleanupItem(root, name)
        if let record = retained[name], record["fingerprint"] == item.fingerprint {
            preserve(name, "reviewed retention: " + (record["reason"] ?? ""))
        } else { plan.review.append(item) }
    }
    plan.remove.sort { $0.name < $1.name }; plan.keep.sort()
    return plan
}

private func cleanupIdle() throws {
    let processes = try run("/bin/ps", ["-axo", "pid=,comm="])
    try requireCleanupIdle(processes: processes, currentPID: getpid())
}
private func requireCleanupIdle(processes: String, currentPID: Int32) throws {
    let blocked = Set(["PhontoManager", "PhontoAutomationAgent", "PhontoUninstaller", "phonto", "cargo", "rustc", "swift", "swiftc", "swift-frontend", "swift-build", "swift-test", "xctest", "xcodebuild", "ffmpeg", "actool"])
    for line in processes.split(separator: "\n") {
        let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard fields.count == 2, Int32(fields[0]) != currentPID else { continue }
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
    for item in plan.review {
        print("REVIEW \(item.name)  \(item.bytes) bytes  fingerprint=\(item.fingerprint)")
    }
    print("Unreviewed artifacts are preserved. Planned removal: \(bytes) logical bytes; outstanding reviews: \(plan.review.count).")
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
                       "retained": plan.keep,
                       "review_required": plan.review.map { ["path": $0.name, "logical_bytes": $0.bytes,
                           "fingerprint": $0.fingerprint] as [String: Any] }], report)
        print("Removed \(plan.remove.count) artifacts; scoped size \(before) -> \(after) logical bytes (before report write).")
        print("Latest report: \(reportName)")
    }
    if !plan.review.isEmpty { print("Cleanup review is incomplete; inspect each REVIEW item before reporting closeout.") }
}

func cleanupSelfTest() throws {
    var uninstallerBlocked = false
    do { try requireCleanupIdle(processes: "1234 /isolated/PhontoUninstaller\n", currentPID: 4321) }
    catch { uninstallerBlocked = true }
    try require(uninstallerBlocked, "Cleanup accepted a running independent Phonto uninstaller")
    try requireCleanupIdle(processes: "4321 /isolated/phonto-maintenance\n1234 /isolated/unrelated\n", currentPID: 4321)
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
    try writeJSON(["format_version": 1, "id": oldID, "target": installed.path,
                   "after_sha256": String(repeating: "c", count: 64)],
                  backups.appendingPathComponent(oldID + "/receipt.json"))
    // A later installation moves the latest pointer, but a prior downgrade's
    // user settings still require explicit retention until restored/discarded.
    let retiredID = "19980101T000000Z-33333333-3333-4333-8333-333333333333"
    let retiredRules = "dist/install-backups/\(retiredID)/automation-state/rules.json"
    let savedPresets = #"{"version":2,"globalEnabled":false,"presets":[{"name":"Saved preset","rules":[]}]}"#
    try put(retiredRules, savedPresets)
    let retiredSettings = backups.appendingPathComponent(retiredID + "/automation-state")
    let retiredHash = try treeHash(retiredSettings)
    try writeJSON(["format_version": 1, "id": retiredID, "target": installed.path,
                   "after_sha256": String(repeating: "b", count: 64),
                   "retired_automation": ["path": "automation-state", "sha256": retiredHash]],
                  backups.appendingPathComponent(retiredID + "/receipt.json"))
    let baseline = try treeHash(fixture)
    let initialPlan = try cleanupPlan(fixture)
    try require(try treeHash(fixture) == baseline, "Dry-run mutated fixture files")
    try require(initialPlan.remove.contains { $0.name == "dist/releases/0.7.9" }, "Old release not selected")
    try require(initialPlan.remove.contains { $0.name == "dist/install-backups/" + oldID },
                "Recognized historical installation receipt was not eligible for cleanup")
    try require(initialPlan.review.contains { $0.name == "dist/releases/notes" },
                "Unknown child of the releases directory was omitted from review")
    try require(!initialPlan.remove.contains { $0.name == "target/debug" }, "Tracked source was selected")
    try require(initialPlan.keep.contains("dist/install-backups/\(retiredID) (retired automation settings; explicit discard required)"),
                "A later installation made saved user presets disposable")
    let cachePlan = try cleanupPlan(fixture, budget: 0)
    try require(cachePlan.remove.contains { $0.name == "target/swift-gui" } && !cachePlan.remove.contains { $0.name == "target/maintenance-tools" }, "Cache budget or maintenance helper retention failed")
    try put("dist/install-backups/\(id)/previous.app/payload", "changed")
    try refused { try applyCleanup(fixture, plan: initialPlan, checkIdle: false) }
    try require(exists(fixture.appendingPathComponent("target/release/old")), "Refusal deleted an artifact")
    try put("dist/install-backups/\(id)/previous.app/payload", "previous")
    try put(retiredRules, "settings changed after preview")
    try refused { try applyCleanup(fixture, plan: initialPlan, checkIdle: false) }
    try require(exists(fixture.appendingPathComponent(retiredRules)), "Changed retired settings were removed")
    try put(retiredRules, savedPresets)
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
    try require(try treeHash(retiredSettings) == retiredHash, "Cleanup lost a prior downgrade's user presets")
    let linkedRoot = temporary.appendingPathComponent("linked-repository")
    try fm.createSymbolicLink(atPath: linkedRoot.path, withDestinationPath: fixture.path)
    try refused { try cleanupRepository(linkedRoot, apply: false) }
    // No release exists for the source candidate. Both existing stable release
    // slots must survive, while a higher unreviewed directory stays protected.
    try put("macos/PhontoApp/Info.plist", "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>CFBundleShortVersionString</key><string>0.9.0</string></dict></plist>")
    try put("dist/releases/0.7.9/old")
    try put("dist/releases/1.0.0/future")
    let candidatePlan = try cleanupPlan(fixture)
    try require(candidatePlan.keep.contains("dist/releases/0.8.1 (current release)") &&
                candidatePlan.keep.contains("dist/releases/0.8.0 (previous release)"),
                "Unreleased candidate displaced an existing stable release")
    try require(candidatePlan.remove.contains { $0.name == "dist/releases/0.7.9" } &&
                !candidatePlan.remove.contains { ["dist/releases/0.8.0", "dist/releases/0.8.1", "dist/releases/1.0.0"].contains($0.name) },
                "Candidate release retention selected the wrong directories")
    try require(candidatePlan.review.contains { $0.name == "dist/releases/1.0.0" },
                "A newer release disappeared from outstanding review")
    try applyCleanup(fixture, plan: candidatePlan, checkIdle: false)
    for name in ["dist/releases/0.8.0/previous", "dist/releases/0.8.1/current", "dist/releases/1.0.0/future", "dist/Phonto.app/current", "dist/Phonto.app.manifest.json"] {
        try require(exists(fixture.appendingPathComponent(name)), "Candidate cleanup removed retained material: \(name)")
    }
    try require(try treeHash(retiredSettings) == retiredHash, "Repeated cleanup lost retained automation settings")
    // A default checker cache counts toward the same budget as build products.
    // It may be evicted without discarding smaller reusable caches or the tool
    // currently performing maintenance.
    try put("target/localization-check-cache/cache", String(repeating: "x", count: 32))
    let localizationPlan = try cleanupPlan(fixture, budget: 16)
    try require(localizationPlan.remove.contains { $0.name == "target/localization-check-cache" } &&
                !localizationPlan.remove.contains { ["target/swift-gui", "target/maintenance-tools"].contains($0.name) },
                "Localization cache was omitted from the shared budget or displaced protected/smaller caches")
    try applyCleanup(fixture, plan: localizationPlan, budget: 16, checkIdle: false)
    try require(!exists(fixture.appendingPathComponent("target/localization-check-cache")) &&
                exists(fixture.appendingPathComponent("target/swift-gui/cache")) &&
                exists(fixture.appendingPathComponent("target/maintenance-tools/helper")),
                "Shared cache eviction did not preserve the intended reusable files")
    try put("dist/local-rollback/old/Phonto.app/payload")
    try put("dist/snapshots/current-source.tar", "unique source snapshot")
    try put("dist/history-reset/private-history.bundle", "protected original history")
    try put("target/unclassified-experiment/cache")
    try put("dist/phonto", "disposable backend build output")
    try put("dist/build-manifest.json", "retired duplicate manifest alias")
    let missingReceiptID = "19970101T000000Z-44444444-4444-4444-8444-444444444444"
    let malformedReceiptID = "19960101T000000Z-55555555-5555-4555-8555-555555555555"
    let invalidReceiptID = "19950101T000000Z-66666666-6666-4666-8666-666666666666"
    try put("dist/install-backups/\(missingReceiptID)/previous.app/payload", "Unverified old backup")
    try put("dist/install-backups/\(malformedReceiptID)/receipt.json", "not a JSON receipt")
    try writeJSON(["format_version": 99, "id": invalidReceiptID, "target": installed.path,
                   "after_sha256": String(repeating: "c", count: 64)],
                  backups.appendingPathComponent(invalidReceiptID + "/receipt.json"))
    try put("dist/install-backups/manual-backup/keep")
    try put("dist/logs/readme.txt", "Unclassified diagnostic notes")
    try put("dist/logs/directory.log/keep", "A log suffix does not authorize deleting a directory")
    try put("dist/releases/0.9.0", "A numeric file is not a release directory")
    let nestedReviews = ["dist/releases/notes", "dist/releases/1.0.0", "dist/releases/0.9.0",
        "dist/install-backups/manual-backup", "dist/logs/readme.txt", "dist/logs/directory.log",
        "dist/install-backups/" + missingReceiptID, "dist/install-backups/" + malformedReceiptID,
        "dist/install-backups/" + invalidReceiptID]
    let unreviewed = try cleanupPlan(fixture)
    try require(unreviewed.review.contains { $0.name == "dist/local-rollback" } &&
                unreviewed.review.contains { $0.name == "dist/snapshots" } &&
                unreviewed.review.contains { $0.name == "dist/history-reset" } &&
                unreviewed.review.contains { $0.name == "dist/unknown" } &&
                unreviewed.review.contains { $0.name == "target/unclassified-experiment" },
                "Manual artifact directories disappeared from cleanup review")
    for name in nestedReviews {
        try require(unreviewed.review.contains { $0.name == name } && !unreviewed.remove.contains { $0.name == name },
                    "Unrecognized nested artifact was hidden or selected for deletion: \(name)")
    }
    let missingSettings = "dist/install-backups/\(missingReceiptID)/automation-state"
    try put(missingSettings + "/rules.json", "Private fixture settings")
    try refused { _ = try cleanupPlan(fixture) }
    try require(exists(fixture.appendingPathComponent(missingSettings + "/rules.json")),
                "Missing receipt made retired settings disposable")
    try fm.removeItem(at: fixture.appendingPathComponent(missingSettings))
    let malformedSettings = "dist/install-backups/\(malformedReceiptID)/automation-state"
    try put(malformedSettings + "/rules.json", "Private fixture settings")
    try refused { _ = try cleanupPlan(fixture) }
    try fm.removeItem(at: fixture.appendingPathComponent(malformedSettings))
    try require(unreviewed.remove.contains { $0.name == "dist/phonto" }, "Staging backend was retained")
    try require(unreviewed.remove.contains { $0.name == "dist/build-manifest.json" } &&
                !unreviewed.remove.contains { $0.name == "dist/Phonto.app.manifest.json" },
                "Duplicate manifest alias cleanup affected the authoritative sidecar")
    let reviewedPath = fixture.appendingPathComponent("dist/retention-review.json")
    // Failure-only fixture mutations above changed directory ctimes. Review
    // the resulting current inventory, not those intentionally stale stamps.
    let reviewable = try cleanupPlan(fixture)
    let entries = Dictionary(uniqueKeysWithValues: reviewable.review.map {
        ($0.name, ["fingerprint": $0.fingerprint, "reason": "Reviewed fixture evidence"])
    })
    try writeJSON(["format_version": 1, "retained": entries], reviewedPath)
    let reviewed = try cleanupPlan(fixture)
    try require(reviewed.review.isEmpty && reviewed.keep.contains { $0.hasPrefix("dist/local-rollback (reviewed retention:") },
                "Matching explicit retention was not recognized")
    let payload = fixture.appendingPathComponent("dist/local-rollback/old/Phonto.app/payload")
    let originalAttributes = try fm.attributesOfItem(atPath: payload.path)
    guard let originalModified = originalAttributes[.modificationDate] as? Date else {
        throw ToolFailure("Fixture payload has no modification date")
    }
    var originalStatus = stat()
    try require(lstat(payload.path, &originalStatus) == 0, "Cannot inspect fixture payload timestamps")
    let writer = try FileHandle(forWritingTo: payload)
    try writer.write(contentsOf: Data("changed".utf8))
    let originalTimes = [originalStatus.st_atimespec, originalStatus.st_mtimespec]
    let restoredTime = originalTimes.withUnsafeBufferPointer { futimens(writer.fileDescriptor, $0.baseAddress) }
    try require(restoredTime == 0, "Cannot restore exact fixture modification time")
    try writer.close()
    let changedAttributes = try fm.attributesOfItem(atPath: payload.path)
    try require((originalAttributes[.size] as? NSNumber) == (changedAttributes[.size] as? NSNumber) &&
                (originalAttributes[.systemFileNumber] as? NSNumber) == (changedAttributes[.systemFileNumber] as? NSNumber) &&
                (changedAttributes[.modificationDate] as? Date)?.timeIntervalSince1970.bitPattern == originalModified.timeIntervalSince1970.bitPattern,
                "Content-change fixture did not preserve size, inode and modification date")
    let changedContentReview = try cleanupPlan(fixture)
    try require(changedContentReview.review.contains { $0.name == "dist/local-rollback" },
                "Same-size content change with restored modification time reused a stale review")
    try put("dist/local-rollback/new/Phonto.app/payload")
    let changedReview = try cleanupPlan(fixture)
    try require(changedReview.review.contains { $0.name == "dist/local-rollback" },
                "Changed manual backup tree reused a stale review")
    try applyCleanup(fixture, plan: changedReview, checkIdle: false)
    try require(exists(fixture.appendingPathComponent("dist/snapshots/current-source.tar")) &&
                exists(fixture.appendingPathComponent("dist/history-reset/private-history.bundle")),
                "A source/history directory name authorized automatic deletion")
    try require(exists(fixture.appendingPathComponent("dist/local-rollback/new/Phonto.app/payload")) &&
                !exists(fixture.appendingPathComponent("dist/phonto")),
                "Review visibility authorized deletion or staging cleanup failed")
    for name in nestedReviews {
        try require(exists(fixture.appendingPathComponent(name)), "Review retention authorized nested artifact deletion: \(name)")
    }
    for name in ["../outside", "dist//unknown", "dist/releases/../unknown", "target/./unknown", "dist/unknown/"] {
        try writeJSON(["format_version": 1, "retained": [name: ["fingerprint": String(repeating: "a", count: 64),
            "reason": "Invalid path"]]], reviewedPath)
        try refused { _ = try cleanupPlan(fixture) }
    }
    print("Cleanup fixtures passed: immutable preview, protected releases/rollback/presets, recognized receipt cleanup, nested unknown preservation, ctime-bound retention review, staging output, shared caches, symlinks, traversal and change refusal")
}
