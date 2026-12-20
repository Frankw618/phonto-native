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
                fault: InstallFault? = nil, beforePreviousMove: (() throws -> Void)? = nil,
                stateRoot: URL? = nil, beforeCommittedCleanup: ((URL) throws -> Void)? = nil) throws -> String {
    try require(source.standardizedFileURL != target.standardizedFileURL, "Source and target are the same app")
    try require(target.pathExtension == "app", "Installation target must end in .app")
    try require(!backups.standardizedFileURL.path.hasPrefix(target.standardizedFileURL.path + "/"), "Backups cannot be inside the app being replaced")
    // Recheck the pinned signer before any source probes and on the actual
    // staged bytes, independently of the shell preflight. Rollback instead
    // uses both hashes in the existing installation receipt.
    let personal = !allowLegacySource && target.standardizedFileURL.path == "/Applications/Phonto.app" &&
        ProcessInfo.processInfo.environment["PHONTO_SIGNING_SHA1"] != nil
    let sourceInfo = try validateApp(source, allowLegacy: allowLegacySource, requirePersonalSigner: personal)
    let retirement: AutomationRetirement?
    let destinationVersion = try string(sourceInfo, "CFBundleShortVersionString")
    // Every replacement must validate the supplied state, including supported
    // upgrades/no-ops and downgrades to a recent but incompatible reader.
    if let stateRoot {
        retirement = try AutomationRetirement(stateRoot: stateRoot, destinationVersion: destinationVersion)
    } else { retirement = nil }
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
    if beforeHash == sourceHash && retirement?.needsStateRetirement != true { return "Already installed and verified" }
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
    try validateApp(stage, allowLegacy: true, requirePersonalSigner: personal)
    try require(try treeHash(stage) == sourceHash && treeHash(source) == sourceHash, "Candidate changed during staging")
    if let beforeHash {
        try require(exists(target) && (try treeHash(target)) == beforeHash, "Installed app changed during preparation")
    } else { try require(!exists(target), "Another app appeared at the installation target") }

    var movedPrevious = false, activated = false
    var retiredState: [String: Any]?
    do {
        // Internal fixture hook only; no command-line path can inject a hook.
        try beforePreviousMove?()
        retiredState = try retirement?.park(in: record)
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
        if let retiredState { receipt["retired_automation"] = retiredState }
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
        try retirement?.restore()
        throw error
    }
    let warnings = committedInstallWarnings(retirement: retirement, previous: movedPrevious ? previous : nil,
                                            expectedPreviousHash: beforeHash, beforeCleanup: beforeCommittedCleanup)
    return (["Installed \(destinationVersion); backup record \(record.path)"] + warnings).joined(separator: "; ")
}

/// The app and its receipt are already committed. Cleanup cannot undo them.
/// The optional operation hook is for isolated fixtures, never command-line input.
private func committedInstallWarnings(retirement: AutomationRetirement?, previous: URL?,
                                      expectedPreviousHash: String?, beforeCleanup: ((URL) throws -> Void)?) -> [String] {
    var warnings: [String] = []
    if let retirement, let path = retirement.retainedStatePath {
        do {
            try beforeCleanup?(path)
            try retirement.finish()
        } catch {
            warnings.append("installation committed, but retired automation cleanup needs attention at \(path.path): \(error)")
        }
    }
    if let previous {
        do {
            if try treeHash(previous) == expectedPreviousHash {
                try beforeCleanup?(previous)
                try fm.removeItem(at: previous)
            } else {
                warnings.append("installation committed; preserved externally changed moved app at \(previous.path)")
            }
        } catch {
            warnings.append("installation committed, but previous application cleanup needs attention at \(previous.path): \(error)")
        }
    }
    return warnings
}

func rollbackApp(target: URL, backups: URL, afterPrecheck: (() throws -> Void)? = nil, stateRoot: URL? = nil) throws -> String {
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
                          expectedSourceHash: expectedPrevious, expectedTargetHash: expectedCurrent, stateRoot: stateRoot)
}

func installerSelfTest(_ app: URL) throws {
    try automationPayloadSelfTest()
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
    let variant = try installerFixtureVariant(app, root: root, suffix: "1")
    let external = try installerFixtureVariant(app, root: root, suffix: "2")
    try signingPolicySelfTest(app, adHocFixture: variant, root: root)
    try installerUninstallGateSelfTest(root, app: app, variant: variant)
    try automationRetirementSelfTest()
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
    let legacy = try installerFixtureVariant(app, root: root, suffix: "legacy", version: "0.10.2")
    try installerCommittedCleanupSelfTest(app, legacy: legacy)
    let downgradeTarget = root.appendingPathComponent("downgrade/Phonto.app")
    let downgradeBackups = root.appendingPathComponent("downgrade/backups")
    let fixtureState = root.appendingPathComponent("downgrade/state")
    _ = try installApp(source: legacy, target: downgradeTarget, backups: downgradeBackups)
    _ = try installApp(source: app, target: downgradeTarget, backups: downgradeBackups)
    try writeJSON(["version": 1, "registered": false], fixtureState.appendingPathComponent("automation/service-state.json"))
    try writeJSON(["version": 1, "enabled": false], fixtureState.appendingPathComponent("automation/rules.json"))
    let automationHash = try treeHash(fixtureState.appendingPathComponent("automation"))
    for fault in [InstallFault.afterPreviousMove, .afterActivation] {
        var failed = false
        do { _ = try installApp(source: legacy, target: downgradeTarget, backups: downgradeBackups, fault: fault, stateRoot: fixtureState) }
        catch { failed = true }
        try require(failed && (try treeHash(fixtureState.appendingPathComponent("automation"))) == automationHash,
                    "Failed downgrade did not restore automation state")
    }
    _ = try rollbackApp(target: downgradeTarget, backups: downgradeBackups, stateRoot: fixtureState)
    try require(!exists(fixtureState.appendingPathComponent("automation")), "Rollback retained live automation state")
    let downgradeReceipt = try readJSON(downgradeBackups.appendingPathComponent("latest.json"))
    let savedAutomation = downgradeBackups.appendingPathComponent(try string(downgradeReceipt, "id")).appendingPathComponent("automation-state")
    try require(try treeHash(savedAutomation) == automationHash, "Rollback receipt did not preserve automation state")

    let beforePresets = try installerFixtureVariant(app, root: root, suffix: "before-presets", version: "0.11.0")
    let withPresets = try installerFixtureVariant(app, root: root, suffix: "with-presets", version: "0.11.1")
    let presetTarget = root.appendingPathComponent("preset-downgrade/Phonto.app")
    let presetBackups = root.appendingPathComponent("preset-downgrade/backups")
    let presetState = root.appendingPathComponent("preset-downgrade/state")
    _ = try installApp(source: beforePresets, target: presetTarget, backups: presetBackups)
    _ = try installApp(source: withPresets, target: presetTarget, backups: presetBackups)
    try writeJSON(["version": 1, "registered": false], presetState.appendingPathComponent("automation/service-state.json"))
    try writeJSON(["version": 2, "globalEnabled": false, "presets": [["name": "Day", "rules": []], ["name": "Night", "rules": []]]],
                  presetState.appendingPathComponent("automation/rules.json"))
    let presetsHash = try treeHash(presetState.appendingPathComponent("automation"))
    for fault in [InstallFault.afterPreviousMove, .afterActivation] {
        var failed = false
        do { _ = try installApp(source: beforePresets, target: presetTarget, backups: presetBackups, fault: fault, stateRoot: presetState) }
        catch { failed = true }
        try require(failed && (try treeHash(presetState.appendingPathComponent("automation"))) == presetsHash,
                    "Failed preset downgrade lost the original presets")
    }
    _ = try rollbackApp(target: presetTarget, backups: presetBackups, stateRoot: presetState)
    try require(!exists(presetState.appendingPathComponent("automation")), "0.11.0 rollback left v2 rules live")
    let presetReceipt = try readJSON(presetBackups.appendingPathComponent("latest.json"))
    let savedPresets = presetBackups.appendingPathComponent(try string(presetReceipt, "id")).appendingPathComponent("automation-state")
    try require(try treeHash(savedPresets) == presetsHash, "Preset rollback lost inactive presets from its receipt")
    _ = try installApp(source: withPresets, target: presetTarget, backups: presetBackups)
    try writeJSON(["version": 1, "globalEnabled": false, "rules": []], presetState.appendingPathComponent("automation/rules.json"))
    let v1Hash = try treeHash(presetState.appendingPathComponent("automation"))
    _ = try rollbackApp(target: presetTarget, backups: presetBackups, stateRoot: presetState)
    try require(try treeHash(presetState.appendingPathComponent("automation")) == v1Hash, "Compatible v1 rollback rewrote automation state")
    if automationUsesAppWrapper(try string(plist(app.appendingPathComponent("Contents/Info.plist")), "CFBundleShortVersionString")) {
        let bare = try installerFixtureVariant(app, root: root, suffix: "bare-helper", version: "0.12.0")
        let wrapperTarget = root.appendingPathComponent("helper-layout/Phonto.app")
        let wrapperBackups = root.appendingPathComponent("helper-layout/backups")
        let wrapperState = root.appendingPathComponent("helper-layout/state")
        _ = try installApp(source: bare, target: wrapperTarget, backups: wrapperBackups)
        _ = try installApp(source: app, target: wrapperTarget, backups: wrapperBackups)
        try writeJSON(["version": 1, "registered": false], wrapperState.appendingPathComponent("automation/service-state.json"))
        try writeJSON(["version": 3, "globalEnabled": false, "autoUpdateLocation": true,
                       "presets": [["name": "Keep exact preset", "rules": []]]], wrapperState.appendingPathComponent("automation/rules.json"))
        let locationHash = try treeHash(wrapperState.appendingPathComponent("automation"))
        for fault in [InstallFault.afterPreviousMove, .afterActivation] {
            var failed = false
            do { _ = try installApp(source: bare, target: wrapperTarget, backups: wrapperBackups, fault: fault, stateRoot: wrapperState) }
            catch { failed = true }
            try require(failed && (try treeHash(wrapperState.appendingPathComponent("automation"))) == locationHash,
                        "Failed wrapper downgrade lost exact automatic-location settings")
        }
        _ = try rollbackApp(target: wrapperTarget, backups: wrapperBackups, stateRoot: wrapperState)
        try require(exists(wrapperTarget.appendingPathComponent(legacyAutomationExecutablePath)) &&
                    !exists(wrapperTarget.appendingPathComponent(automationHelperBundlePath)), "Rollback did not restore the actual bare-helper layout")
        try require(!exists(wrapperState.appendingPathComponent("automation")), "Bare-helper rollback retained unsupported automatic-location opt-in")
        let wrapperReceipt = try readJSON(wrapperBackups.appendingPathComponent("latest.json"))
        let saved = wrapperBackups.appendingPathComponent(try string(wrapperReceipt, "id")).appendingPathComponent("automation-state")
        try require(try treeHash(saved) == locationHash, "Helper-layout rollback lost original settings")
        _ = try installApp(source: app, target: wrapperTarget, backups: wrapperBackups)
        try writeJSON(["version": 3, "globalEnabled": false, "autoUpdateLocation": false,
                       "presets": [["name": "Compatible preset", "rules": []]]], wrapperState.appendingPathComponent("automation/rules.json"))
        try writeJSON(["version": 2, "recentResults": []], wrapperState.appendingPathComponent("automation/runtime.json"))
        let compatibleHash = try treeHash(wrapperState.appendingPathComponent("automation"))
        _ = try rollbackApp(target: wrapperTarget, backups: wrapperBackups, stateRoot: wrapperState)
        try require(try treeHash(wrapperState.appendingPathComponent("automation")) == compatibleHash,
                    "Compatible disabled v3/v2 state changed during bare-helper rollback")
    }
    let beforeResources = try installerFixtureVariant(app, root: root, suffix: "before-resources", version: "0.15.2")
    let resourceTarget = root.appendingPathComponent("resource-downgrade/Phonto.app")
    let resourceBackups = root.appendingPathComponent("resource-downgrade/backups")
    let resourceState = root.appendingPathComponent("resource-downgrade/state")
    _ = try installApp(source: beforeResources, target: resourceTarget, backups: resourceBackups)
    _ = try installApp(source: app, target: resourceTarget, backups: resourceBackups)
    let protectedRoot = resourceState.appendingPathComponent("managed-media")
    try fm.createDirectory(at: protectedRoot, withIntermediateDirectories: true)
    try Data("Synthetic protected media; must survive a refused downgrade.".utf8)
        .write(to: protectedRoot.appendingPathComponent("fixture"))
    let protectedHash = try treeHash(resourceState)
    let protectedAppHash = try treeHash(resourceTarget)
    let protectedReceipt = try Data(contentsOf: resourceBackups.appendingPathComponent("latest.json"))
    for useRollback in [false, true] {
        var rejected = false
        do {
            if useRollback { _ = try rollbackApp(target: resourceTarget, backups: resourceBackups, stateRoot: resourceState) }
            else { _ = try installApp(source: beforeResources, target: resourceTarget, backups: resourceBackups, stateRoot: resourceState) }
        } catch { rejected = true }
        try require(rejected && treeHash(resourceTarget) == protectedAppHash && treeHash(resourceState) == protectedHash,
                    "Actual installer/rollback accepted protected media or changed a refused downgrade")
        try require(try Data(contentsOf: resourceBackups.appendingPathComponent("latest.json")) == protectedReceipt,
                    "Refused protected-media downgrade changed its receipt")
    }
    try fm.removeItem(at: protectedRoot) // Isolated fixture only.
    let recoveryState = resourceState.appendingPathComponent("automation")
    try writeJSON(["version": 1, "registered": false], recoveryState.appendingPathComponent("service-state.json"))
    try writeJSON(["version": 6, "globalEnabled": false, "presets": []], recoveryState.appendingPathComponent("rules.json"))
    try writeJSON(["version": 4, "resourceRecovery": ["phase": "paused", "message": "Synthetic resource pause"]],
                  recoveryState.appendingPathComponent("runtime.json"))
    let recoveryStateHash = try treeHash(recoveryState)
    _ = try rollbackApp(target: resourceTarget, backups: resourceBackups, stateRoot: resourceState)
    try require(!exists(recoveryState), "Actual rollback left a resource pause for an incompatible runtime reader")
    let resourceReceipt = try readJSON(resourceBackups.appendingPathComponent("latest.json"))
    let savedRecoveryState = resourceBackups.appendingPathComponent(try string(resourceReceipt, "id"))
        .appendingPathComponent("automation-state")
    try require(try treeHash(savedRecoveryState) == recoveryStateHash,
                "Actual rollback did not preserve the resource-pause state in its receipt")
    print("Installer fixtures passed: initial install, replacement faults/races, rollback, protected-media refusal, resource-pause retirement, preset retirement and exact restoration")
}

private func installerFixtureVariant(_ app: URL, root: URL, suffix: String, version: String? = nil) throws -> URL {
    let variant = root.appendingPathComponent("Fixture-\(suffix).app")
    try copyApp(app, variant)
    let infoURL = variant.appendingPathComponent("Contents/Info.plist")
    var info = try plist(infoURL)
    info["CFBundleVersion"] = try string(info, "CFBundleVersion") + "." + suffix
    if let version { info["CFBundleShortVersionString"] = version }
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: infoURL, options: .atomic)
    try configureFixtureAutomationLayout(variant, info: info)
    let manifestURL = variant.appendingPathComponent(buildManifestPath)
    var manifest = try readJSON(manifestURL)
    manifest["app_version"] = info["CFBundleShortVersionString"]
    manifest["app_build"] = info["CFBundleVersion"]
    // Disposable downgrade/race fixtures always sign locally. Keep them
    // independent of private keys even when the candidate uses a certificate.
    manifest["signing_mode"] = SigningMode.adhoc.rawValue
    manifest["signing"] = SigningMode.adhoc.label
    manifest.removeValue(forKey: "files")
    try writeJSON(manifest, manifestURL)
    try run("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", backendSigningID,
                                  variant.appendingPathComponent("Contents/Helpers/phonto").path])
    try signApp(variant.appendingPathComponent(uninstallerBundlePath))
    try signApp(variant)
    try sealAppManifest(variant)
    try validateApp(variant)
    return variant
}

func installerCommittedCleanupSelfTest(_ app: URL, legacy suppliedLegacy: URL? = nil) throws {
    let root = fm.temporaryDirectory.appendingPathComponent("phonto-committed-install-test-\(UUID().uuidString)")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let legacy = try suppliedLegacy ?? installerFixtureVariant(app, root: root, suffix: "cleanup-legacy", version: "0.10.2")
    let originalHash = try treeHash(app), installedHash = try treeHash(legacy)
    var failures: [String] = []
    for scenario in ["previous-failure", "retirement-failure", "both-failures", "retirement-and-changed-previous"] {
        do {
            let directory = root.appendingPathComponent(scenario)
            let target = directory.appendingPathComponent("Applications/Phonto.app")
            let backups = directory.appendingPathComponent("backups")
            let state = directory.appendingPathComponent("state")
            _ = try installApp(source: app, target: target, backups: backups)
            try writeJSON(["version": 1, "registered": false], state.appendingPathComponent("automation/service-state.json"))
            try writeJSON(["version": 1, "enabled": false], state.appendingPathComponent("automation/rules.json"))
            let automationHash = try treeHash(state.appendingPathComponent("automation"))
            var retiredPath: URL?, previousPath: URL?
            let message = try installApp(source: legacy, target: target, backups: backups, stateRoot: state, beforeCommittedCleanup: { path in
                if path.lastPathComponent.hasPrefix(".automation-retired-") {
                    retiredPath = path
                    let parent = target.deletingLastPathComponent()
                    let previousName = try fm.contentsOfDirectory(atPath: parent.path)
                        .first { $0.hasPrefix(".Phonto-previous-") }
                    previousPath = previousName.map { parent.appendingPathComponent($0) }
                    if scenario == "retirement-and-changed-previous", let previousPath {
                        try Data("later external change".utf8).write(to: previousPath.appendingPathComponent("later-change"))
                    }
                    if scenario != "previous-failure" { throw ToolFailure("Injected retirement cleanup failure") }
                } else if scenario == "previous-failure" || scenario == "both-failures" {
                    throw ToolFailure("Injected previous app cleanup failure")
                }
            })
            try require(try treeHash(target) == installedHash, "Cleanup failure rolled back the committed application")
            let receiptURL = backups.appendingPathComponent("latest.json")
            let receipt = try readJSON(receiptURL)
            let record = backups.appendingPathComponent(try string(receipt, "id"))
            try require(receipt["before_sha256"] as? String == originalHash && receipt["after_sha256"] as? String == installedHash,
                        "Cleanup failure changed the committed receipt")
            try require(try Data(contentsOf: record.appendingPathComponent("receipt.json")) == Data(contentsOf: receiptURL),
                        "Cleanup failure changed the latest receipt independently")
            try require(try treeHash(record.appendingPathComponent("previous.app")) == originalHash &&
                        treeHash(record.appendingPathComponent("automation-state")) == automationHash,
                        "Cleanup failure changed a committed rollback backup")
            guard let retiredPath, let previousPath else { throw ToolFailure("Cleanup fixtures did not reach the committed phase") }
            try require(message.hasPrefix("Installed ") && !exists(state.appendingPathComponent("automation")),
                        "Cleanup failure changed the installation outcome or restored retired live state")
            let keepsRetirement = scenario != "previous-failure"
            let keepsPrevious = scenario != "retirement-failure"
            try require(exists(retiredPath) == keepsRetirement && exists(previousPath) == keepsPrevious,
                        "Committed cleanup lost retained evidence or skipped unrelated cleanup")
            if keepsRetirement {
                try require(message.contains("Injected retirement cleanup failure") && message.contains(retiredPath.path),
                            "Retirement cleanup warning or retained path was lost")
            }
            if keepsPrevious {
                let detail = scenario == "retirement-and-changed-previous" ? "externally changed" : "Injected previous app cleanup failure"
                try require(message.contains(detail) && message.contains(previousPath.path),
                            "Previous application cleanup warning or retained path was lost. Expected \(detail) at \(previousPath.path); received: \(message)")
            }
            if scenario == "retirement-and-changed-previous" {
                try require(try Data(contentsOf: previousPath.appendingPathComponent("later-change")) == Data("later external change".utf8),
                            "Cleanup removed the later external change")
            }
            print("Committed install cleanup fixture passed: \(scenario)")
        } catch { failures.append("\(scenario): \(error)") }
    }
    try require(failures.isEmpty, failures.joined(separator: "\n"))
}

private func installerUninstallGateSelfTest(_ root: URL, app: URL, variant: URL) throws {
    let gateRoot = root.appendingPathComponent("uninstall-replacement")
    let target = gateRoot.appendingPathComponent("Phonto.app")
    let backups = gateRoot.appendingPathComponent("backups")
    _ = try installApp(source: app, target: target, backups: backups)
    _ = try installApp(source: variant, target: target, backups: backups)
    for kind in ["pending", "complete", "unknown", "malformed", "marker-link", "marker-directory", "orphan", "directory-link", "directory-file"] {
        let state = gateRoot.appendingPathComponent("state-\(kind)")
        try makeUninstallGateFixture(state, kind: kind)
        let beforeApp = try maintenanceFixtureSnapshot(target)
        let beforeHistory = try maintenanceFixtureSnapshot(backups)
        let beforeState = try maintenanceFixtureSnapshot(state)
        for operation in ["install", "rollback", "no-op"] {
            var rejected = false
            do {
                if operation == "rollback" { _ = try rollbackApp(target: target, backups: backups, stateRoot: state) }
                else { _ = try installApp(source: operation == "no-op" ? variant : app, target: target, backups: backups, stateRoot: state) }
            } catch { rejected = true }
            try require(rejected, "\(operation) accepted retained uninstall state: \(kind)")
            try require(try maintenanceFixtureSnapshot(target) == beforeApp, "Refused \(operation) changed app identity or bytes")
            try require(try maintenanceFixtureSnapshot(backups) == beforeHistory, "Refused \(operation) changed installation history")
            try require(try maintenanceFixtureSnapshot(state) == beforeState, "Refused \(operation) changed uninstall state")
        }
    }
    let lateState = gateRoot.appendingPathComponent("late-state")
    try fm.createDirectory(at: lateState, withIntermediateDirectories: true)
    let beforeApp = try maintenanceFixtureSnapshot(target)
    let latest = backups.appendingPathComponent("latest.json")
    let beforeReceipt = try maintenanceFixtureSnapshot(latest)
    var lateSnapshot: Data?
    var rejected = false
    do {
        _ = try installApp(source: app, target: target, backups: backups, beforePreviousMove: {
            try makeUninstallGateFixture(lateState, kind: "pending")
            lateSnapshot = try maintenanceFixtureSnapshot(lateState)
        }, stateRoot: lateState)
    } catch { rejected = true }
    try require(rejected && lateSnapshot != nil, "Replacement accepted a late uninstall marker")
    try require(try maintenanceFixtureSnapshot(target) == beforeApp, "Late refusal replaced the app")
    try require(try maintenanceFixtureSnapshot(latest) == beforeReceipt, "Late refusal changed the latest receipt")
    try require(try maintenanceFixtureSnapshot(lateState) == lateSnapshot, "Late refusal changed retained uninstall evidence")

    // Simulate completed finalization by removing only this fixture's marker
    // and state. A fresh install and receipt-backed rollback must be allowed.
    try fm.removeItem(at: lateState)
    _ = try installApp(source: app, target: target, backups: backups, stateRoot: lateState)
    _ = try rollbackApp(target: target, backups: backups, stateRoot: lateState)
    try require(try treeHash(target) == treeHash(variant), "Clean post-uninstall rollback failed")
    try require(!exists(lateState), "Installation recreated completed uninstall state")
    print("Uninstall replacement fixtures passed: marker/orphan/link refusal for install, rollback and no-op; exact identity preservation; late marker; clean finalized state")
}

/// Convert the copied candidate to the actual historical payload shape before
/// resealing it. Merely relabeling a nested helper as 0.12.0 is not a legacy test.
private func configureFixtureAutomationLayout(_ app: URL, info: [String: Any]) throws {
    let version = try string(info, "CFBundleShortVersionString")
    let bare = app.appendingPathComponent(legacyAutomationExecutablePath)
    let nested = app.appendingPathComponent(automationHelperBundlePath)
    let launchAgents = app.appendingPathComponent("Contents/Library/LaunchAgents")
    let agentPlist = launchAgents.appendingPathComponent("local.frank.phonto.manager.automation.plist")
    let probePlist = launchAgents.appendingPathComponent("local.frank.phonto.manager.location-probe.plist")
    if version.compare("0.11.0", options: .numeric) == .orderedAscending {
        for path in [bare, nested, agentPlist, probePlist] where exists(path) { try fm.removeItem(at: path) }
        return
    }
    if automationUsesAppWrapper(version) {
        try require(exists(nested) && !exists(bare), "Fixture source has the wrong automation layout")
        let path = nested.appendingPathComponent("Contents/Info.plist")
        var helperInfo = try plist(path)
        for key in ["CFBundleShortVersionString", "CFBundleVersion", "LSMinimumSystemVersion"] { helperInfo[key] = info[key] }
        try PropertyListSerialization.data(fromPropertyList: helperInfo, format: .xml, options: 0).write(to: path, options: .atomic)
        try signApp(nested)
    } else if exists(nested) {
        try require(!exists(bare), "Fixture source contains both automation layouts")
        try fm.copyItem(at: app.appendingPathComponent(nestedAutomationExecutablePath), to: bare)
        try fm.removeItem(at: nested)
        try run("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", automationHelperBundleID, bare.path])
    }
    for path in [agentPlist, probePlist] where exists(path) {
        var value = try plist(path)
        value["BundleProgram"] = automationExecutablePath(version)
        try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0).write(to: path, options: .atomic)
    }
    if version.compare("0.12.0", options: .numeric) == .orderedAscending, exists(probePlist) {
        try fm.removeItem(at: probePlist)
    }
}
