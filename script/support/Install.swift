import Foundation

enum InstallFault { case afterPreviousMove, afterActivation }

func backupDirectory(_ root: URL) throws {
    let marker = root.appendingPathComponent(".phonto-install-history.json")
    if !exists(root) { try fm.createDirectory(at: root, withIntermediateDirectories: true) }
    let attrs = try fm.attributesOfItem(atPath: root.path)
    try require(attrs[.type] as? FileAttributeType == .typeDirectory, "Backup root must be a regular directory")
    if exists(marker) {
        let value = try readJSON(marker)
        try require(value["bundle_identifier"] as? String == bundleID && value["format_version"] as? Int == 1, "Unrecognized installation history")
    } else {
        try require(try fm.contentsOfDirectory(atPath: root.path).isEmpty, "Refusing to reuse a nonempty unmanaged backup directory")
        try writeJSON(["format_version": 1, "bundle_identifier": bundleID], marker)
    }
}

@discardableResult
func installApp(source: URL, target: URL, backups: URL, allowLegacySource: Bool = false,
                expectedSourceHash: String? = nil, expectedTargetHash: String? = nil,
                fault: InstallFault? = nil, beforePreviousMove: (() throws -> Void)? = nil) throws -> String {
    try require(source.standardizedFileURL != target.standardizedFileURL, "Source and target are the same app")
    try require(target.pathExtension == "app", "Installation target must end in .app")
    try require(!backups.standardizedFileURL.path.hasPrefix(target.standardizedFileURL.path + "/"), "Backups cannot be inside the app being replaced")
    let sourceInfo = try validateApp(source, allowLegacy: allowLegacySource)
    let sourceHash = try treeHash(source)
    try require(expectedSourceHash == nil || sourceHash == expectedSourceHash, "Candidate no longer matches the requested backup; refusing replacement")
    var beforeHash: String?
    if exists(target) {
        try validateApp(target, allowLegacy: true)
        beforeHash = try treeHash(target)
    }
    // A rollback pins both hashes from its receipt. Never resample a later
    // valid installation or modified backup as a new acceptable baseline.
    try require(expectedTargetHash == nil || beforeHash == expectedTargetHash, "Installed app no longer matches the requested rollback; refusing replacement")
    if beforeHash == sourceHash { return "Already installed and verified" }
    try backupDirectory(backups)
    let id = "\(stamp())-\(UUID().uuidString)"
    let record = backups.appendingPathComponent(id)
    try fm.createDirectory(at: record, withIntermediateDirectories: false)
    if let beforeHash {
        let saved = record.appendingPathComponent("previous.app")
        try copyApp(target, saved)
        try validateApp(saved, allowLegacy: true)
        try require(try treeHash(saved) == beforeHash, "Previous version backup verification failed")
    }
    let parent = target.deletingLastPathComponent()
    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
    let stage = parent.appendingPathComponent(".Phonto-stage-\(id).app")
    let previous = parent.appendingPathComponent(".Phonto-previous-\(id).app")
    defer { if exists(stage) { try? fm.removeItem(at: stage) } }
    try copyApp(source, stage)
    try validateApp(stage, allowLegacy: true)
    try require(try treeHash(stage) == sourceHash && treeHash(source) == sourceHash, "Candidate changed during staging")
    if let beforeHash {
        try require(exists(target) && (try treeHash(target)) == beforeHash, "Installed app changed during preparation")
    } else { try require(!exists(target), "Another app appeared at the installation target") }

    var movedPrevious = false, activated = false
    do {
        // Internal fixture hook only; no command-line path can inject a hook.
        try beforePreviousMove?()
        if let beforeHash {
            try fm.moveItem(at: target, to: previous)
            movedPrevious = true
            // The target may have changed after its last preflight hash. The
            // moved directory is now stable enough to compare before activation.
            // On mismatch the catch path puts these exact later bytes back.
            try require(try treeHash(previous) == beforeHash, "Installed app changed immediately before replacement; refusing activation")
        }
        if fault == .afterPreviousMove { throw ToolFailure("Injected failure after previous version move") }
        try fm.moveItem(at: stage, to: target); activated = true
        if fault == .afterActivation { throw ToolFailure("Injected failure after activation") }
        try validateApp(target, allowLegacy: true)
        try require(try treeHash(target) == sourceHash, "Installed payload verification failed")
        var receipt: [String: Any] = ["format_version": 1, "id": id, "target": target.standardizedFileURL.path,
                                      "after_sha256": sourceHash, "app_version": try string(sourceInfo, "CFBundleShortVersionString")]
        if let beforeHash { receipt["before_sha256"] = beforeHash }
        try writeJSON(receipt, record.appendingPathComponent("receipt.json"))
        try writeJSON(receipt, backups.appendingPathComponent("latest.json"))
    } catch {
        // Roll back only the candidate we just activated. Preserve an unexpected
        // external modification and its backup rather than deleting new work.
        if activated && exists(target) {
            guard (try? treeHash(target)) == sourceHash else {
                throw ToolFailure("Installation failed and the target changed externally; preserved backup at \(record.path)")
            }
            try fm.removeItem(at: target)
        }
        if movedPrevious {
            try require(!exists(target), "Cannot restore moved app over an external change; preserved moved app: \(previous.path); baseline backup: \(record.path)")
            try fm.moveItem(at: previous, to: target)
        }
        throw error
    }
    if movedPrevious {
        if (try? treeHash(previous)) == beforeHash { try? fm.removeItem(at: previous) }
        else { return "Installed \(try string(sourceInfo, "CFBundleShortVersionString")); preserved externally changed moved app at \(previous.path); backup record \(record.path)" }
    }
    return "Installed \(try string(sourceInfo, "CFBundleShortVersionString")); backup record \(record.path)"
}

func rollbackApp(target: URL, backups: URL, afterPrecheck: (() throws -> Void)? = nil) throws -> String {
    try backupDirectory(backups)
    let receipt = try readJSON(backups.appendingPathComponent("latest.json"))
    try require(receipt["format_version"] as? Int == 1 && receipt["target"] as? String == target.standardizedFileURL.path, "Rollback history belongs to another target")
    let id = try string(receipt, "id")
    try require(id.count < 100 && id.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-")).contains($0) }, "Invalid installation backup id")
    let expectedCurrent = try string(receipt, "after_sha256")
    let expectedPrevious = try string(receipt, "before_sha256")
    try require(try treeHash(target) == expectedCurrent, "Current app no longer matches the latest install; refusing rollback")
    let source = backups.appendingPathComponent(id).appendingPathComponent("previous.app")
    try require(try treeHash(source) == expectedPrevious, "Previous app backup has changed")
    // Internal fixture hook exercises changes after the receipt checks but
    // before installApp independently validates and stages the exact same pair.
    try afterPrecheck?()
    return try installApp(source: source, target: target, backups: backups, allowLegacySource: true,
                          expectedSourceHash: expectedPrevious, expectedTargetHash: expectedCurrent)
}

func installerSelfTest(_ app: URL) throws {
    try validateApp(app)
    let root = fm.temporaryDirectory.appendingPathComponent("phonto-installer-test-\(UUID().uuidString)")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let target = root.appendingPathComponent("Applications/Phonto.app")
    let backups = root.appendingPathComponent("backups")
    _ = try installApp(source: app, target: target, backups: backups)
    let firstHash = try treeHash(target)

    // Two valid, distinct fixture builds exercise replacement without running
    // either executable or touching /Applications or the user's wallpaper data.
    func fixtureVariant(_ suffix: String) throws -> URL {
        let variant = root.appendingPathComponent("Fixture-\(suffix).app")
        try copyApp(app, variant)
        let infoURL = variant.appendingPathComponent("Contents/Info.plist")
        var info = try plist(infoURL)
        info["CFBundleVersion"] = try string(info, "CFBundleVersion") + "." + suffix
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: infoURL, options: .atomic)
        let manifestURL = variant.appendingPathComponent(buildManifestPath)
        var manifest = try readJSON(manifestURL)
        manifest["app_build"] = info["CFBundleVersion"]
        manifest.removeValue(forKey: "files")
        try writeJSON(manifest, manifestURL)
        try signApp(variant)
        try sealAppManifest(variant)
        try validateApp(variant)
        return variant
    }
    let variant = try fixtureVariant("1")
    let external = try fixtureVariant("2")
    let externalHash = try treeHash(external)
    for fault in [InstallFault.afterPreviousMove, .afterActivation] {
        var failed = false
        do { _ = try installApp(source: variant, target: target, backups: backups, fault: fault) }
        catch { failed = true }
        try require(failed && (try treeHash(target)) == firstHash, "Installation failure did not restore the exact old app")
    }

    func replaceFixture(_ destination: URL, with replacement: URL) throws {
        try require(destination.path.hasPrefix(root.path + "/"), "Fixture path escaped temporary root")
        try fm.removeItem(at: destination)
        try copyApp(replacement, destination)
    }
    let receiptBeforeRace = try Data(contentsOf: backups.appendingPathComponent("latest.json"))
    var moveRaceRefused = false
    do {
        _ = try installApp(source: variant, target: target, backups: backups, beforePreviousMove: {
            try replaceFixture(target, with: external)
        })
    } catch { moveRaceRefused = true }
    try require(moveRaceRefused && (try treeHash(target)) == externalHash, "Replacement lost a valid app installed immediately before the move")
    try require(try Data(contentsOf: backups.appendingPathComponent("latest.json")) == receiptBeforeRace, "Rejected replacement changed latest history")
    try replaceFixture(target, with: app)

    _ = try installApp(source: variant, target: target, backups: backups)
    try require(try treeHash(target) == treeHash(variant), "Successful installation differs from candidate")
    _ = try rollbackApp(target: target, backups: backups)
    try require(try treeHash(target) == firstHash, "Rollback differs from the original app")

    // Replacing either side with another correctly signed Phonto build must
    // still fail after rollback has pinned its receipt's hashes. An invalid
    // plist alone would only test validation, not this baseline-resampling bug.
    for changeSource in [false, true] {
        let raceRoot = root.appendingPathComponent(changeSource ? "rollback-source-race" : "rollback-target-race")
        let raceTarget = raceRoot.appendingPathComponent("Phonto.app")
        let raceBackups = raceRoot.appendingPathComponent("backups")
        _ = try installApp(source: app, target: raceTarget, backups: raceBackups)
        _ = try installApp(source: variant, target: raceTarget, backups: raceBackups)
        let latestURL = raceBackups.appendingPathComponent("latest.json")
        let latestBytes = try Data(contentsOf: latestURL)
        let receipt = try readJSON(latestURL)
        let previousApp = raceBackups.appendingPathComponent(try string(receipt, "id")).appendingPathComponent("previous.app")
        let destination = changeSource ? previousApp : raceTarget
        let unchangedTargetHash = try treeHash(raceTarget)
        var refusedRace = false
        do {
            _ = try rollbackApp(target: raceTarget, backups: raceBackups, afterPrecheck: {
                try replaceFixture(destination, with: external)
            })
        } catch { refusedRace = true }
        try require(refusedRace, "Rollback accepted a replacement after its receipt precheck")
        try require(try treeHash(destination) == externalHash, "Rollback overwrote the concurrent replacement")
        try require(try treeHash(raceTarget) == (changeSource ? unchangedTargetHash : externalHash), "Rejected rollback changed the target")
        try require(try Data(contentsOf: latestURL) == latestBytes, "Rejected rollback changed latest history")
    }

    let originalInfo = try Data(contentsOf: target.appendingPathComponent("Contents/Info.plist"))
    try Data("external change".utf8).write(to: target.appendingPathComponent("Contents/Info.plist"))
    var refused = false
    do { _ = try rollbackApp(target: target, backups: backups) } catch { refused = true }
    try require(refused, "Rollback failed to reject an externally changed app")
    try originalInfo.write(to: target.appendingPathComponent("Contents/Info.plist"))
    print("Installer fixtures passed: initial install, two failure points, update, rollback, three valid-app replacement races, external-change refusal")
}
