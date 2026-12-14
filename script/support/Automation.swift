import Foundation
import Darwin

/// Only receives an explicit state root. Installer fixtures never infer HOME.
/// Transaction backups are inspected but never migrated or deleted.
final class AutomationRetirement {
    let stateRoot: URL
    let live: URL
    private(set) var expectedHash: String?
    private var parked: URL?
    var retainedStatePath: URL? { parked }
    private var locks: [Int32] = []
    private let maximumJournalVersion: Int
    private let supportsProtectedResources: Bool
    private var retiresState = true
    var needsStateRetirement: Bool { retiresState && expectedHash != nil }

    init(stateRoot: URL, destinationVersion: String = "0.10.2") throws {
        self.stateRoot = stateRoot
        live = stateRoot.appendingPathComponent("automation")
        supportsProtectedResources = destinationVersion.compare("0.16.0", options: .numeric) != .orderedAscending
        maximumJournalVersion = destinationVersion.compare("0.21.0", options: .numeric) != .orderedAscending ? 12 :
            destinationVersion.compare("0.19.5", options: .numeric) != .orderedAscending ? 10 :
            destinationVersion.compare("0.19.4", options: .numeric) != .orderedAscending ? 9 :
            destinationVersion.compare("0.17.0", options: .numeric) != .orderedAscending ? 8 : supportsProtectedResources ? 7 :
            (destinationVersion.compare("0.11.0", options: .numeric) == .orderedAscending ? 3 : 5)
        var prepared = false
        defer {
            if !prepared {
                for descriptor in locks { close(descriptor) }
                locks = []
            }
        }
        try Self.rejectLinks(stateRoot)
        try verifyProtectedMedia()
        // Hold existing locks through replacement. Never remove a lock while
        // its owner is active, and never create a lock in a fixture's HOME.
        for lock in [stateRoot.appendingPathComponent("operation.lock"), live.appendingPathComponent("agent.lock"),
                     live.appendingPathComponent("rules.lock"), live.appendingPathComponent("runtime.lock"),
                     live.appendingPathComponent("manual.lock")] {
            try Self.rejectLinks(lock)
            let fd = open(lock.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            if fd < 0 {
                if errno == ENOENT { continue }
                for held in locks { close(held) }
                locks = []
                throw ToolFailure("Cannot inspect an automation/backend lock; refusing downgrade")
            }
            if flock(fd, LOCK_EX | LOCK_NB) != 0 {
                close(fd)
                for held in locks { close(held) }
                locks = []
                throw ToolFailure("Automation or a backend transaction is still active; refusing downgrade")
            }
            locks.append(fd)
        }
        try Self.requireNoUninstallState(stateRoot)
        try Self.requireCompatibleJournals(stateRoot, maximumVersion: maximumJournalVersion)
        if exists(live) {
            try require(try fm.attributesOfItem(atPath: live.path)[.type] as? FileAttributeType == .typeDirectory,
                        "Automation state must be a regular directory")
            let state = live.appendingPathComponent("service-state.json")
            if exists(state) {
                let object = try readJSON(state)
                try require(object["version"] as? Int == 1 && object["registered"] as? Bool == false,
                            "Disable and unregister Phonto automation before downgrading")
            }
            let names = try fm.contentsOfDirectory(atPath: live.path)
            // Control records use Foundation's atomic writer. Unlike rules and
            // runtime, they have no recognized .name.UUID.tmp recovery format.
            try require(!names.contains(where: { $0.hasPrefix(".manual-request.json.") }),
                        "Unknown temporary manual request; preserve it for inspection before downgrade")
            var manualRequestVersion: Int?
            if names.contains("manual-request.json") {
                let request = live.appendingPathComponent("manual-request.json")
                try Self.rejectLinks(request)
                try require(try fm.attributesOfItem(atPath: request.path)[.type] as? FileAttributeType == .typeRegular,
                            "Automation manual requests must be regular files")
                let value = try readJSON(request)
                guard let version = value["version"] as? Int, [1, 2].contains(version) else {
                    throw ToolFailure("Unknown manual-request version; preserve it for inspection before downgrade")
                }
                if version == 2 {
                    try require(["locationAuthorization", "libraryMutation"].contains(value["purpose"] as? String ?? ""),
                                "Unknown manual-request purpose; preserve it for inspection before downgrade")
                }
                manualRequestVersion = version
            }
            if destinationVersion.compare("0.11.0", options: .numeric) != .orderedAscending {
                let supportsLocationState = destinationVersion.compare("0.12.0", options: .numeric) != .orderedAscending
                let supportsAlignmentState = destinationVersion.compare("0.13.0", options: .numeric) != .orderedAscending
                let supportsRuleSetState = destinationVersion.compare("0.14.0", options: .numeric) != .orderedAscending
                let supportsSolarAltitude = destinationVersion.compare("0.15.0", options: .numeric) != .orderedAscending
                let maximumRulesVersion = supportsSolarAltitude ? 6 : supportsRuleSetState ? 5 : supportsAlignmentState ? 4 : supportsLocationState ? 3 :
                    (destinationVersion.compare("0.11.1", options: .numeric) == .orderedAscending ? 1 : 2)
                let maximumRuntimeVersion = supportsProtectedResources ? 4 : supportsAlignmentState ? 3 : supportsLocationState ? 2 : 1
                retiresState = manualRequestVersion == 2 && !supportsRuleSetState
                for name in names {
                    let isRules = name == "rules.json" || Self.isTemporaryRecord(name, prefix: ".rules.json.")
                    let isRuntime = name == "runtime.json" || Self.isTemporaryRecord(name, prefix: ".runtime.json.")
                    if isRules || isRuntime {
                        let file = live.appendingPathComponent(name)
                        try Self.rejectLinks(file)
                        try require(try fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType == .typeRegular,
                                    "Automation records must be regular files")
                        let object = try readJSON(file)
                        let version = object["version"] as? Int
                        try require(version != nil && (1...(isRules ? 6 : 4)).contains(version!),
                                    "Unknown automation record version; preserve it for inspection before downgrade")
                        retiresState = retiresState || version! > (isRules ? maximumRulesVersion : maximumRuntimeVersion)
                        if isRules, destinationVersion.compare("0.12.2", options: .numeric) == .orderedAscending {
                            for key in ["globalEnabled", "autoUpdateLocation"] where object[key] != nil {
                                try require(object[key] is Bool, "Invalid automation enablement state; preserve it before downgrade")
                            }
                            // Older builds can read JSON v3 but do not include
                            // the complete product authorization/recovery flow. Preserve
                            // complete settings in the receipt instead of making
                            // a lossy rewrite or implicitly enabling older code.
                            retiresState = retiresState || object["globalEnabled"] as? Bool == true ||
                                object["autoUpdateLocation"] as? Bool == true
                        }
                    }
                    if !supportsLocationState && ["manual.lock", "manual-request.json", "manual-ready.json", "manual-completed.json"].contains(name) {
                        retiresState = true
                    }
                }
            }
            expectedHash = try treeHash(live)
        } else { expectedHash = nil }
        prepared = true
    }

    deinit { for fd in locks { close(fd) } }

    private func verifyProtectedMedia() throws {
        let managedMedia = stateRoot.appendingPathComponent("managed-media")
        try Self.rejectLinks(managedMedia)
        try require(supportsProtectedResources || !exists(managedMedia),
                    "Protected wallpaper copies require Phonto 0.16.0 or later. This downgrade could leave stale recovery references; use a compatible build. No wallpaper data was changed.")
    }

    func park(in record: URL) throws -> [String: Any]? {
        try verifyProtectedMedia()
        try Self.requireNoUninstallState(stateRoot)
        try Self.requireCompatibleJournals(stateRoot, maximumVersion: maximumJournalVersion)
        guard let expectedHash else {
            try require(!exists(live), "Automation state appeared during downgrade preparation")
            return nil
        }
        try require(try treeHash(live) == expectedHash, "Automation state changed during downgrade preparation")
        // Compatible v1 rules remain byte-for-byte intact. Keeping their full
        // snapshot guard also rejects a concurrent save upgrading them to v2.
        guard retiresState else { return nil }
        let backup = record.appendingPathComponent("automation-state")
        try fm.copyItem(at: live, to: backup)
        try require(try treeHash(backup) == expectedHash && treeHash(live) == expectedHash,
                    "Automation backup differs from the reviewed state")
        let holding = stateRoot.appendingPathComponent(".automation-retired-\(UUID().uuidString)")
        try fm.moveItem(at: live, to: holding)
        parked = holding
        try require(try treeHash(holding) == expectedHash, "Automation state changed immediately before downgrade")
        return ["path": "automation-state", "sha256": expectedHash]
    }

    func restore() throws {
        guard let parked else { return }
        try require(!exists(live), "An external automation directory appeared; preserved retired state at \(parked.path)")
        try fm.moveItem(at: parked, to: live)
        self.parked = nil
    }

    func finish() throws {
        guard let parked else { return }
        try require(try treeHash(parked) == expectedHash, "Retired automation state changed; preserved it at \(parked.path)")
        try fm.removeItem(at: parked)
        self.parked = nil
    }

    private static func rejectLinks(_ path: URL) throws {
        var current = path
        while current.path != "/" {
            if let attributes = try? fm.attributesOfItem(atPath: current.path),
               attributes[.type] as? FileAttributeType == .typeSymbolicLink {
                let allowed = ["/tmp": "private/tmp", "/var": "private/var"]
                try require(allowed[current.path] == fm.destinationOfSymbolicLink(atPath: current.path),
                            "Symbolic link in automation state path")
            }
            current.deleteLastPathComponent()
        }
    }

    private static func isTemporaryRecord(_ name: String, prefix: String) -> Bool {
        guard name.hasPrefix(prefix), name.hasSuffix(".tmp") else { return false }
        let token = String(name.dropFirst(prefix.count).dropLast(4))
        return UUID(uuidString: token) != nil
    }

    private static func entryStatus(_ path: URL) throws -> stat? {
        var info = stat()
        if lstat(path.path, &info) == 0 { return info }
        try require(errno == ENOENT, "Cannot inspect retained maintenance state; refusing replacement")
        return nil
    }

    private static func requireNoUninstallState(_ stateRoot: URL) throws {
        try rejectLinks(stateRoot)
        guard let root = try entryStatus(stateRoot) else { return }
        try require(root.st_mode & S_IFMT == S_IFDIR, "State root must be a regular directory; refusing replacement")
        // Wallpaper removal can commit while app/preferences finalization is
        // still pending. No marker phase, including complete or an unknown
        // version, authorizes replacing the app reviewed by that uninstaller.
        let marker = stateRoot.appendingPathComponent("maintenance.json")
        try require(try entryStatus(marker) == nil,
                    "Phonto uninstall has retained maintenance state. Finish or recover it with the current uninstaller before replacing the app; evidence was preserved.")
        let directory = stateRoot.appendingPathComponent("uninstall")
        if let before = try entryStatus(directory) {
            try require(before.st_mode & S_IFMT == S_IFDIR,
                        "Unrecognized uninstall state; preserve it for inspection before replacement")
            try require(try fm.contentsOfDirectory(atPath: directory.path).isEmpty,
                        "Phonto uninstall has retained transaction evidence. Finish or recover it before replacing the app; evidence was preserved.")
            guard let after = try entryStatus(directory) else {
                throw ToolFailure("Uninstall state changed during inspection; refusing replacement")
            }
            try require(before.st_dev == after.st_dev && before.st_ino == after.st_ino &&
                        before.st_mode == after.st_mode && before.st_size == after.st_size &&
                        before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec && before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec &&
                        before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec && before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
                        "Uninstall state changed during inspection; refusing replacement")
        }
        guard let after = try entryStatus(stateRoot) else {
            throw ToolFailure("State root changed during inspection; refusing replacement")
        }
        try require(root.st_dev == after.st_dev && root.st_ino == after.st_ino && root.st_mode == after.st_mode &&
                    (try entryStatus(marker)) == nil,
                    "Maintenance state changed during inspection; refusing replacement")
    }

    static func requireCompatibleJournals(_ stateRoot: URL, maximumVersion: Int = 3) throws {
        func inspectJournal(_ journal: URL) throws {
            try rejectLinks(journal)
            guard let info = try entryStatus(journal) else { return }
            try require(info.st_mode & S_IFMT == S_IFREG, "Transaction journal must be a regular file; refusing replacement")
            let value = try readJSON(journal)
            guard let version = value["version"] as? Int, let phase = value["phase"] as? String else {
                throw ToolFailure("Unrecognized transaction journal; inspect it with the current Phonto before downgrade")
            }
            let pending = ["prepared", "applying", "rolling_back"].contains(phase)
            try require(pending || ["committed", "rolled_back", "restored", "aborted"].contains(phase),
                        "Unrecognized transaction phase; refusing replacement")
            // Every journal generation can retain an interrupted writer's
            // recovery state, even when its process and operation lock are gone.
            try require(!pending,
                        "An unfinished transaction prevents replacement. Recover it with the current Phonto first.")
            try require(version <= maximumVersion,
                        "A newer transaction journal prevents downgrade. Complete the current Phonto's transaction cleanup first; backups were preserved.")
            let operations = [2: "rename", 3: "reorder", 5: "activate", 6: "repair", 7: "protect", 8: "repair",
                              9: "catalog_upgrade", 10: "catalog_upgrade", 12: "repair"]
            let recognized = (version == 1 || version == 11) ? (value["operation"] == nil || value["operation"] is NSNull) :
                (operations[version] != nil && value["operation"] as? String == operations[version])
            try require(recognized &&
                        (value["version"] as? NSNumber).map { CFGetTypeID($0) != CFBooleanGetTypeID() } == true,
                        "Unsupported transaction journal; refusing replacement")
        }
        func inspectCleanupReceipt(_ receipt: URL) throws {
            try rejectLinks(receipt)
            guard let info = try entryStatus(receipt) else { return }
            try require(info.st_mode & S_IFMT == S_IFREG, "Cleanup receipt must be a regular file; refusing replacement")
            let value = try readJSON(receipt)
            guard let version = value["version"] as? Int, [1, 2].contains(version) else {
                throw ToolFailure("Unsupported cleanup receipt version; preserve it for inspection before replacement")
            }
            // A v2 cleanup receipt outlives journal.json and each removed file.
            // Its original entry inventory still establishes the reader needed
            // to finish a partly removed v8 publication witness safely.
            guard version == 2 else { return }
            guard let kind = value["kind"] as? String,
                  ["transaction", "legacy_setup", "unpublished_staging", "durable_staging", "durable_generation"].contains(kind),
                  let entries = value["entries"] as? [[String: Any]],
                  entries.allSatisfy({ $0["name"] is String }) else {
                throw ToolFailure("Unrecognized cleanup receipt; preserve it for inspection before replacement")
            }
            let names = Set(entries.compactMap { $0["name"] as? String })
            if names.contains(where: { $0.hasPrefix("layer-trial-") }) {
                try require(kind == "unpublished_staging" && maximumVersion >= 11,
                            "A layer trial cleanup receipt prevents downgrade. Finish cleanup first.")
            }
            if !names.isDisjoint(with: ["retired-video.mov", "retired-thumbnail.png"]) {
                try require(kind == "transaction" && maximumVersion >= 11,
                            "A media displacement receipt prevents downgrade. Finish transaction cleanup first.")
            }
            let publicationNames = ["publish-video.mov", "publish-thumbnail.png"]
            if !names.isDisjoint(with: publicationNames) {
                try require(kind == "transaction" && maximumVersion >= 8,
                            "A v8 repair cleanup receipt prevents downgrade. Finish its cleanup with Phonto 0.17.0 or later; evidence was preserved.")
            }
        }
        for folder in ["backups", "cleanup"] {
            let parent = stateRoot.appendingPathComponent(folder)
            try rejectLinks(parent)
            guard exists(parent) else { continue }
            for entry in try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) {
                if entry.lastPathComponent == ".DS_Store" {
                    try rejectLinks(entry)
                    try require(((try entryStatus(entry)?.st_mode) ?? 0) & S_IFMT == S_IFREG,
                                "Unexpected cleanup directory metadata; refusing replacement")
                    continue
                }
                if folder == "backups" && entry.lastPathComponent.hasPrefix("txn-encode-") {
                    let lease = open(entry.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    try require(lease >= 0, "Could not inspect active import staging")
                    defer { close(lease) }
                    try require(flock(lease, LOCK_EX | LOCK_NB) == 0, "An import is still preparing media. Finish it before replacing Phonto.")
                }
                try inspectJournal(entry.appendingPathComponent("journal.json"))
                if folder == "cleanup" { try inspectCleanupReceipt(entry.appendingPathComponent("cleanup.json")) }
            }
        }
    }
}

func automationRetirementSelfTest() throws {
    let root = fm.temporaryDirectory.appendingPathComponent("phonto-automation-retirement-\(UUID().uuidString)")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    try uninstallReplacementGateSelfTest(root)
    try legacyJournalPhaseCompatibilitySelfTest(root)
    try catalogUpgradeJournalCompatibilitySelfTest(root)
    let state = root.appendingPathComponent("state"), record = root.appendingPathComponent("receipt")
    try writeJSON(["version": 1, "registered": false], state.appendingPathComponent("automation/service-state.json"))
    try writeJSON(["private_rule": "fixture"], state.appendingPathComponent("automation/rules.json"))
    try fm.createDirectory(at: record, withIntermediateDirectories: true)
    let original = try treeHash(state.appendingPathComponent("automation"))
    let retirement = try AutomationRetirement(stateRoot: state)
    _ = try retirement.park(in: record)
    try require(!exists(state.appendingPathComponent("automation")), "Downgrade left live automation state")
    try require(try treeHash(record.appendingPathComponent("automation-state")) == original, "Automation receipt backup changed")
    try retirement.restore()
    try require(try treeHash(state.appendingPathComponent("automation")) == original, "Failed downgrade did not restore automation")
    for phase in ["applying", "committed"] {
        try writeJSON(["version": 5, "operation": "activate", "phase": phase], state.appendingPathComponent("backups/txn-test/journal.json"))
        var rejected = false
        do { _ = try AutomationRetirement(stateRoot: state) } catch { rejected = true }
        try require(rejected, "Downgrade accepted an incompatible activation journal")
    }
    try fm.removeItem(at: state.appendingPathComponent("backups"))
    let lockPath = state.appendingPathComponent("operation.lock")
    let fd = open(lockPath.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
    try require(fd >= 0, "Could not create isolated backend lock fixture")
    try require(flock(fd, LOCK_EX | LOCK_NB) == 0, "Could not lock isolated backend fixture")
    var activeRejected = false
    do { _ = try AutomationRetirement(stateRoot: state) } catch { activeRejected = true }
    close(fd)
    try require(activeRejected, "Downgrade accepted an active backend transaction")
    let raced = try AutomationRetirement(stateRoot: state)
    try writeJSON(["private_rule": "changed"], state.appendingPathComponent("automation/rules.json"))
    var rejected = false
    do { _ = try raced.park(in: root.appendingPathComponent("race-receipt")) } catch { rejected = true }
    try require(rejected && exists(state.appendingPathComponent("automation")), "Downgrade overwrote a concurrent state change")
    try checkJournalIdentityAndLateMedia(root)
    try automationPresetRetirementSelfTest(root)
    try automationLocationRetirementSelfTest(root)
    try automationHelperAuthorizationRetirementSelfTest(root)
    try automationAlignmentRetirementSelfTest(root)
    try automationRuleSetRetirementSelfTest(root)
    try automationSolarAltitudeRetirementSelfTest(root)
    try automationResourceRecoveryRetirementSelfTest(root)
    try automationCompatibilityMatrixSelfTest(root)
    print("Automation retirement fixtures passed: backup, restoration, compatible preservation, preset/location/manual/alignment/rule-set/solar-altitude retirement, journal compatibility, active-lock rejection, concurrent-change refusal")
}

private func automationCompatibilityMatrixSelfTest(_ root: URL) throws {
    // The support tool is built from absolute source paths. Read the same small
    // fixture used by Swift model and Rust uninstall tests; no installed state.
    var sourceRoot = URL(fileURLWithPath: #filePath)
    for _ in 0..<3 { sourceRoot.deleteLastPathComponent() }
    let matrix = try readJSON(sourceRoot.appendingPathComponent("tests/fixtures/protocol/automation/compatibility-matrix.json"))
    guard matrix["format_version"] as? Int == 1,
          let records = matrix["records"] as? [[String: Any]] else {
        throw ToolFailure("Invalid automation compatibility matrix")
    }
    for record in records {
        guard let kind = record["kind"] as? String,
              let accepted = record["accepted_versions"] as? [Int],
              let rejected = record["rejected_versions"] as? [Int],
              let filenames = record["filenames"] as? [String],
              let template = record["template"] as? [String: Any],
              let destinations = record["installer_destinations"] as? [[String: Any]] else {
            throw ToolFailure("Incomplete automation compatibility record")
        }
        for destination in destinations {
            guard let appVersion = destination["version"] as? String,
                  let maximumVersion = destination["maximum_record_version"] as? Int else {
                throw ToolFailure("Invalid automation compatibility destination")
            }
            for version in accepted + rejected {
                for (index, filename) in filenames.enumerated() {
                    let state = root.appendingPathComponent("matrix-\(kind)-\(appVersion)-\(version)-\(index)")
                    let live = state.appendingPathComponent("automation")
                    try writeJSON(["version": 1, "registered": false], live.appendingPathComponent("service-state.json"))
                    var value = template; value["version"] = version
                    try writeJSON(value, live.appendingPathComponent(filename))
                    let original = try treeHash(live)
                    var inspection: AutomationRetirement?
                    do { inspection = try AutomationRetirement(stateRoot: state, destinationVersion: appVersion) }
                    catch {
                        try require(!accepted.contains(version), "Installer rejected known \(kind) v\(version): \(error)")
                    }
                    if accepted.contains(version) {
                        try require(inspection?.needsStateRetirement == (version > maximumVersion),
                                    "Incorrect \(kind) v\(version) preservation decision for \(appVersion)")
                    } else {
                        try require(inspection == nil, "Installer accepted unknown \(kind) v\(version)")
                    }
                    try require(try treeHash(live) == original, "Compatibility inspection modified \(filename)")
                }
            }
        }
    }
}

private func automationResourceRecoveryRetirementSelfTest(_ root: URL) throws {
    for destination in ["0.15.2", "0.16.0"] {
        for temporary in [false, true] {
            let state = root.appendingPathComponent("resource-recovery-\(destination)-\(temporary)")
            let live = state.appendingPathComponent("automation")
            let name = temporary ? ".runtime.json.11111111-1111-4111-8111-111111111111.tmp" : "runtime.json"
            try writeJSON(["version": 1, "registered": false], live.appendingPathComponent("service-state.json"))
            try writeJSON(["version": 4, "resourceRecovery": ["phase": "paused", "targetID": "11111111-1111-4111-8111-111111111111", "message": "Inspect resources before resuming."]], live.appendingPathComponent(name))
            let original = try treeHash(live)
            let receipt = root.appendingPathComponent("resource-recovery-receipt-\(destination)-\(temporary)")
            try fm.createDirectory(at: receipt, withIntermediateDirectories: true)
            let retirement = try AutomationRetirement(stateRoot: state, destinationVersion: destination)
            let shouldRetire = destination == "0.15.2"
            try require(retirement.needsStateRetirement == shouldRetire, "Incorrect resource-pause compatibility decision")
            let result = try retirement.park(in: receipt)
            if shouldRetire {
                try require(result != nil && !exists(live), "Old helper could ignore the persisted resource pause")
                try retirement.restore()
            } else { try require(result == nil, "Compatible resource-pause state was unnecessarily retired") }
            try require(try treeHash(live) == original, "Resource-pause compatibility changed source bytes")
        }
    }
    let protected = root.appendingPathComponent("protected-media-downgrade")
    try fm.createDirectory(at: protected.appendingPathComponent("managed-media"), withIntermediateDirectories: true)
    var rejected = false
    do { _ = try AutomationRetirement(stateRoot: protected, destinationVersion: "0.15.2") } catch { rejected = true }
    try require(rejected && exists(protected.appendingPathComponent("managed-media")), "Legacy downgrade accepted protected media or deleted its format marker")
    do { _ = try AutomationRetirement(stateRoot: protected, destinationVersion: "0.16.0") }
    for (version, operation) in [(6, "repair"), (7, "protect"), (8, "repair")] {
        let state = root.appendingPathComponent("resource-journal-\(version)")
        let journal = state.appendingPathComponent("backups/txn-fixture/journal.json")
        for phase in ["prepared", "applying", "rolling_back", "committed", "restored", "rolled_back", "aborted"] {
            try writeJSON(["version": version, "operation": operation, "phase": phase], journal)
            var oldRejected = false
            do { _ = try AutomationRetirement(stateRoot: state, destinationVersion: "0.15.2") } catch { oldRejected = true }
            try require(oldRejected, "Legacy downgrade accepted a resource journal")
            let pending = ["prepared", "applying", "rolling_back"].contains(phase)
            let snapshot = try maintenanceFixtureSnapshot(state)
            for destination in ["0.16.0", "0.17.0"] {
                var currentRejected = false
                do { _ = try AutomationRetirement(stateRoot: state, destinationVersion: destination) } catch { currentRejected = true }
                try require(currentRejected == (pending || (version == 8 && destination == "0.16.0")),
                            "Resource journal compatibility failed for version \(version), \(phase), destination \(destination)")
                try require(try maintenanceFixtureSnapshot(state) == snapshot, "Journal compatibility changed retained evidence")
            }
        }
    }
    try cleanupRepairJournalCompatibilitySelfTest(root)
}

private func cleanupRepairJournalCompatibilitySelfTest(_ root: URL) throws {
    for (name, kind) in [("retired-video.mov", "transaction"), ("retired-thumbnail.png", "transaction"),
                         ("layer-trial-Ab22Cd/trial.mov", "unpublished_staging")] {
        let state = root.appendingPathComponent("modern-cleanup-\(UUID().uuidString)")
        let entry = state.appendingPathComponent("cleanup/txn-test")
        try fm.createDirectory(at: entry, withIntermediateDirectories: true)
        try writeJSON(["version": 2, "id": "txn-test", "kind": kind, "entries": [["name": name]]],
                      entry.appendingPathComponent("cleanup.json"))
        let before = try maintenanceFixtureSnapshot(state)
        for destination in ["0.20.0", "0.21.0"] {
            let accepted = (try? AutomationRetirement(stateRoot: state, destinationVersion: destination)) != nil
            try require(accepted == (destination == "0.21.0"), "Cleanup receipt allowed incompatible reader")
            try require(try maintenanceFixtureSnapshot(state) == before, "Cleanup compatibility changed retained evidence")
        }
    }
    for kind in ["journal", "receipt", "receipt-without-witness", "pending", "future-journal", "future-receipt"] {
        let state = root.appendingPathComponent("cleanup-repair-\(kind)")
        let entry = state.appendingPathComponent("cleanup/txn-fixture")
        try fm.createDirectory(at: entry, withIntermediateDirectories: true)
        try Data("synthetic Finder metadata".utf8).write(to: entry.deletingLastPathComponent().appendingPathComponent(".DS_Store"))
        if ["journal", "pending", "future-journal"].contains(kind) {
            try writeJSON(["version": kind == "future-journal" ? 11 : 8,
                           "operation": "repair", "phase": kind == "pending" ? "applying" : "rolled_back"],
                          entry.appendingPathComponent("journal.json"))
        } else {
            func stamp(_ name: String, directory: Bool) -> [String: Any] {
                ["name": name, "directory": directory, "bytes": 0, "device": 1, "inode": 1,
                 "seconds": 0, "nanos": 0, "changed_seconds": 0, "changed_nanos": 0]
            }
            try writeJSON(["version": kind == "future-receipt" ? 3 : 2, "id": "txn-fixture",
                           "kind": "transaction", "root": stamp("", directory: true),
                           "entries": [stamp("publish-video.mov", directory: false)]],
                          entry.appendingPathComponent("cleanup.json"))
            if kind == "receipt" { try Data("retained publication witness".utf8).write(to: entry.appendingPathComponent("publish-video.mov")) }
        }
        try require(!exists(state.appendingPathComponent("backups")), "Cleanup compatibility fixture must have no backup journals")
        let before = try maintenanceFixtureSnapshot(state)
        for destination in ["0.16.0", "0.17.0", "0.19.5"] {
            var rejected = false
            do { _ = try AutomationRetirement(stateRoot: state, destinationVersion: destination) } catch { rejected = true }
            let expected = destination == "0.16.0" || ["pending", "future-journal", "future-receipt"].contains(kind)
            try require(rejected == expected, "Cleanup repair compatibility failed: \(kind), \(destination)")
            try require(try maintenanceFixtureSnapshot(state) == before, "Cleanup compatibility changed retained evidence")
        }
    }
    print("Cleanup repair compatibility fixtures passed: v8 journals, receipt-only witnesses, pending/future refusal and exact preservation")
}

private func legacyJournalPhaseCompatibilitySelfTest(_ root: URL) throws {
    for version in [1, 2, 3] {
        for phase in ["prepared", "applying", "rolling_back", "committed", "restored", "rolled_back", "aborted", "unrecognized"] {
            let state = root.appendingPathComponent("legacy-journal-phase-\(version)-\(phase)")
            var value: [String: Any] = ["version": version, "phase": phase]
            if version > 1 { value["operation"] = version == 2 ? "rename" : "reorder" }
            try writeJSON(value, state.appendingPathComponent("backups/txn-fixture/journal.json"))
            let snapshot = try maintenanceFixtureSnapshot(state)
            for destination in ["0.10.2", "0.19.3", "0.19.4", "0.19.5"] {
                var rejected = false
                do { _ = try AutomationRetirement(stateRoot: state, destinationVersion: destination) }
                catch { rejected = true }
                let terminal = ["committed", "restored", "rolled_back", "aborted"].contains(phase)
                try require(rejected != terminal,
                            "Legacy transaction phase compatibility failed: v\(version), \(phase), destination \(destination)")
                try require(try maintenanceFixtureSnapshot(state) == snapshot,
                            "Legacy transaction phase inspection changed retained evidence")
            }
        }
    }
    print("Legacy transaction phase fixtures passed: pending/unknown refusal and terminal preservation")
}

private func catalogUpgradeJournalCompatibilitySelfTest(_ root: URL) throws {
    let phases = ["prepared", "applying", "rolling_back", "committed", "restored", "rolled_back", "aborted"]
    for (version, minimumReader) in [(9, "0.19.4"), (10, "0.19.5"), (11, "0.21.0"), (12, "0.21.0")] {
        for folder in ["backups", "cleanup"] {
            for phase in phases {
                let state = root.appendingPathComponent("catalog-upgrade-v\(version)-\(folder)-\(phase)")
                let journal = state.appendingPathComponent("\(folder)/txn-fixture/journal.json")
                var record: [String: Any] = ["version": version, "phase": phase]
                if version != 11 { record["operation"] = version == 12 ? "repair" : "catalog_upgrade" }
                try writeJSON(record, journal)
                let snapshot = try maintenanceFixtureSnapshot(state)
                for destination in ["0.17.0", "0.19.3", "0.19.4", "0.19.5", "0.20.0", "0.21.0"] {
                    var rejected = false
                    do { _ = try AutomationRetirement(stateRoot: state, destinationVersion: destination) }
                    catch { rejected = true }
                    let pending = ["prepared", "applying", "rolling_back"].contains(phase)
                    let incompatible = destination.compare(minimumReader, options: .numeric) == .orderedAscending
                    try require(rejected == (pending || incompatible),
                                "Catalog upgrade journal compatibility failed: v\(version), \(folder), \(phase), destination \(destination)")
                    try require(try maintenanceFixtureSnapshot(state) == snapshot,
                                "Catalog upgrade compatibility inspection changed retained evidence")
                }
            }
        }
    }
    for (label, version, operation, phase) in [
        ("v9-unknown-operation", 9, "rename", "committed"),
        ("v10-unknown-operation", 10, "rename", "committed"),
        ("v11-unknown-operation", 11, "catalog_upgrade", "committed"),
        ("v12-unknown-operation", 12, "rename", "committed"),
        ("future-version", 13, "catalog_upgrade", "committed"),
        ("v9-unknown-phase", 9, "catalog_upgrade", "unrecognized"),
        ("v10-unknown-phase", 10, "catalog_upgrade", "unrecognized")
    ] {
        let state = root.appendingPathComponent("catalog-upgrade-\(label)")
        try writeJSON(["version": version, "operation": operation, "phase": phase],
                      state.appendingPathComponent("backups/txn-fixture/journal.json"))
        let snapshot = try maintenanceFixtureSnapshot(state)
        var rejected = false
        do { _ = try AutomationRetirement(stateRoot: state, destinationVersion: "0.21.0") }
        catch { rejected = true }
        try require(rejected && (try maintenanceFixtureSnapshot(state)) == snapshot,
                    "Replacement accepted or changed an unsupported catalog upgrade journal: \(label)")
    }
    for (label, destination, version, phase) in [
        ("v9-older-reader", "0.19.3", 9, "committed"),
        ("v10-older-reader", "0.19.4", 10, "committed"),
        ("v9-pending", "0.19.5", 9, "applying"),
        ("v10-pending", "0.19.5", 10, "applying"),
        ("future", "0.19.5", 11, "committed")
    ] {
        let state = root.appendingPathComponent("catalog-upgrade-late-\(label)")
        try fm.createDirectory(at: state, withIntermediateDirectories: true)
        let retirement = try AutomationRetirement(stateRoot: state, destinationVersion: destination)
        try writeJSON(["version": version, "operation": "catalog_upgrade", "phase": phase],
                      state.appendingPathComponent("backups/txn-fixture/journal.json"))
        let snapshot = try maintenanceFixtureSnapshot(state)
        var rejected = false
        do { _ = try retirement.park(in: root.appendingPathComponent("catalog-upgrade-receipt-\(label)")) }
        catch { rejected = true }
        try require(rejected && (try maintenanceFixtureSnapshot(state)) == snapshot,
                    "Replacement ignored a catalog journal published after preflight: \(label)")
    }
    print("Catalog upgrade compatibility fixtures passed: v9/v10 readers, pending/future/invalid refusal, late publication and exact preservation")
}

// Test-only byte and identity snapshot. It does not follow links or include
// access times, which ordinary reads may legitimately update.
func maintenanceFixtureSnapshot(_ root: URL) throws -> Data {
    var records: [String: Any] = [:]
    func visit(_ path: URL, _ name: String) throws {
        var info = stat()
        if lstat(path.path, &info) != 0 {
            try require(errno == ENOENT, "Cannot inspect isolated fixture")
            records[name] = "absent"
            return
        }
        var record: [String: Any] = ["device": info.st_dev, "inode": info.st_ino,
            "mode": info.st_mode, "uid": info.st_uid, "links": info.st_nlink, "size": info.st_size,
            "mtime": [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec],
            "ctime": [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]]
        switch info.st_mode & S_IFMT {
        case S_IFREG: record["sha256"] = sha(try Data(contentsOf: path))
        case S_IFLNK: record["link"] = try fm.destinationOfSymbolicLink(atPath: path.path)
        default: break
        }
        records[name] = record
        if info.st_mode & S_IFMT == S_IFDIR {
            for child in try fm.contentsOfDirectory(atPath: path.path).sorted() {
                try visit(path.appendingPathComponent(child), name + "/" + child)
            }
        }
    }
    try visit(root, ".")
    return try jsonData(records)
}

private func uninstallReplacementGateSelfTest(_ root: URL) throws {
    let fixtureRoot = root.appendingPathComponent("uninstall-gate")
    for kind in ["pending", "complete", "unknown", "malformed", "marker-link", "marker-directory", "orphan", "directory-link", "directory-file"] {
        let state = fixtureRoot.appendingPathComponent(kind)
        try makeUninstallGateFixture(state, kind: kind)
        let snapshot = try maintenanceFixtureSnapshot(state)
        var rejected = false
        do { _ = try AutomationRetirement(stateRoot: state, destinationVersion: "0.17.0") }
        catch { rejected = true }
        try require(rejected, "Replacement accepted retained uninstall state: \(kind)")
        try require(try maintenanceFixtureSnapshot(state) == snapshot, "Rejected replacement changed uninstall evidence: \(kind)")
    }
    for kind in ["absent", "empty", "empty-uninstall"] {
        let state = fixtureRoot.appendingPathComponent(kind)
        if kind != "absent" { try fm.createDirectory(at: state, withIntermediateDirectories: true) }
        if kind == "empty-uninstall" { try fm.createDirectory(at: state.appendingPathComponent("uninstall"), withIntermediateDirectories: false) }
        let snapshot = try maintenanceFixtureSnapshot(state)
        do { _ = try AutomationRetirement(stateRoot: state, destinationVersion: "0.17.0") }
        try require(try maintenanceFixtureSnapshot(state) == snapshot, "Clean post-uninstall state was changed")
    }
    let lateState = fixtureRoot.appendingPathComponent("late-marker")
    try fm.createDirectory(at: lateState, withIntermediateDirectories: true)
    let retirement = try AutomationRetirement(stateRoot: lateState, destinationVersion: "0.17.0")
    try makeUninstallGateFixture(lateState, kind: "pending")
    let snapshot = try maintenanceFixtureSnapshot(lateState)
    var rejected = false
    do { _ = try retirement.park(in: fixtureRoot.appendingPathComponent("late-receipt")) }
    catch { rejected = true }
    try require(rejected && (try maintenanceFixtureSnapshot(lateState)) == snapshot,
                "Replacement accepted or changed uninstall evidence published after preflight")
}

func makeUninstallGateFixture(_ state: URL, kind: String) throws {
    try fm.createDirectory(at: state, withIntermediateDirectories: true)
    let marker = state.appendingPathComponent("maintenance.json")
    let directory = state.appendingPathComponent("uninstall")
    switch kind {
    case "pending", "complete", "unknown":
        try writeJSON(["version": kind == "unknown" ? 999 : 1, "phase": kind], marker)
    case "malformed": try Data("{broken".utf8).write(to: marker)
    case "marker-link": try fm.createSymbolicLink(atPath: marker.path, withDestinationPath: "missing-marker")
    case "marker-directory": try fm.createDirectory(at: marker, withIntermediateDirectories: false)
    case "orphan": try writeJSON(["phase": "committed"], directory.appendingPathComponent("fixture/journal.json"))
    case "directory-link": try fm.createSymbolicLink(atPath: directory.path, withDestinationPath: "missing-uninstall")
    case "directory-file": try Data("unrecognized".utf8).write(to: directory)
    default: throw ToolFailure("Unknown uninstall gate fixture")
    }
}

private func automationSolarAltitudeRetirementSelfTest(_ root: URL) throws {
    let rules: [String: Any] = ["version": 6, "globalEnabled": false, "autoUpdateLocation": false,
        "presets": [["name": "Synthetic daylight", "rules": [["trigger": ["solarAltitude": ["degrees": -6, "direction": "falling"]]]]]]]
    for destination in ["0.13.0", "0.14.0", "0.15.0"] {
        for temporary in [false, true] {
            let state = root.appendingPathComponent("altitude-\(destination)-\(temporary)")
            let live = state.appendingPathComponent("automation")
            let name = temporary ? ".rules.json.11111111-1111-4111-8111-111111111111.tmp" : "rules.json"
            try writeJSON(["version": 1, "registered": false], live.appendingPathComponent("service-state.json"))
            try writeJSON(rules, live.appendingPathComponent(name))
            let original = try treeHash(live)
            let receipt = root.appendingPathComponent("altitude-receipt-\(destination)-\(temporary)")
            try fm.createDirectory(at: receipt, withIntermediateDirectories: true)
            let retirement = try AutomationRetirement(stateRoot: state, destinationVersion: destination)
            let shouldRetire = destination != "0.15.0"
            try require(retirement.needsStateRetirement == shouldRetire, "Incorrect solar-altitude downgrade decision")
            let result = try retirement.park(in: receipt)
            if shouldRetire {
                try require(result != nil && !exists(live) && treeHash(receipt.appendingPathComponent("automation-state")) == original,
                            "Solar-altitude downgrade did not preserve the complete state")
                try retirement.restore()
            } else { try require(result == nil, "Compatible solar-altitude state was unnecessarily retired") }
            try require(try treeHash(live) == original, "Solar-altitude compatibility handling changed the source bytes")
        }
    }
}

private func automationRuleSetRetirementSelfTest(_ root: URL) throws {
    let requestID = "33333333-3333-4333-8333-333333333333"
    let presetID = "11111111-1111-4111-8111-111111111111"
    let rules: [String: Any] = ["version": 5, "globalEnabled": false, "autoUpdateLocation": false,
        "activePresetID": presetID, "presets": [["id": presetID, "name": "Preserve the rule set", "rules": []]]]
    func manual(_ purpose: String) -> [String: Any] {
        ["version": 2, "requestID": requestID, "purpose": purpose, "requestedAt": 0,
         "ownerPID": 123456, "ownerInstanceID": presetID]
    }
    let records: [(String, String, [String: Any])] = [
        ("rules", "rules.json", rules),
        ("temporary-rules", ".rules.json.11111111-1111-4111-8111-111111111111.tmp", rules),
        ("location-purpose-without-rules", "manual-request.json", manual("locationAuthorization")),
        ("library-purpose-without-rules", "manual-request.json", manual("libraryMutation"))
    ]
    for destination in ["0.12.3", "0.13.0", "0.14.0"] {
        for (name, filename, value) in records {
            let state = root.appendingPathComponent("rule-set-\(destination)-\(name)")
            let live = state.appendingPathComponent("automation")
            try writeJSON(["version": 1, "registered": false], live.appendingPathComponent("service-state.json"))
            try writeJSON(value, live.appendingPathComponent(filename))
            let original = try treeHash(live)
            let record = root.appendingPathComponent("rule-set-receipt-\(destination)-\(name)")
            try fm.createDirectory(at: record, withIntermediateDirectories: true)
            let retirement = try AutomationRetirement(stateRoot: state, destinationVersion: destination)
            let shouldRetire = destination != "0.14.0"
            try require(retirement.needsStateRetirement == shouldRetire, "Incorrect rule-set/manual-purpose downgrade decision")
            let result = try retirement.park(in: record)
            if shouldRetire {
                try require(result != nil && !exists(live) && treeHash(record.appendingPathComponent("automation-state")) == original,
                            "Rule-set/manual-purpose downgrade did not preserve the entire state")
                try retirement.restore()
            } else { try require(result == nil, "Compatible rule-set/manual-purpose state was unnecessarily retired") }
            try require(try treeHash(live) == original, "Rule-set/manual-purpose restoration changed the original bytes")
        }
    }
    let legacy = root.appendingPathComponent("manual-v1-preserved-by-0.13.0")
    try writeJSON(["version": 1, "requestID": requestID], legacy.appendingPathComponent("automation/manual-request.json"))
    let legacyHash = try treeHash(legacy.appendingPathComponent("automation"))
    do {
        let retirement = try AutomationRetirement(stateRoot: legacy, destinationVersion: "0.13.0")
        try require(!retirement.needsStateRetirement, "Compatible legacy manual state was unnecessarily retired")
    }
    try require(try treeHash(legacy.appendingPathComponent("automation")) == legacyHash, "Legacy manual state was rewritten")

    let invalid: [(String, String, [String: Any])] = [
        ("future-purpose", "manual-request.json", manual("futurePurpose")),
        ("missing-purpose", "manual-request.json", ["version": 2]),
        ("unknown-temporary", ".manual-request.json.11111111-1111-4111-8111-111111111111.tmp", manual("libraryMutation"))
    ]
    for destination in ["0.10.2", "0.13.0", "0.14.0"] {
        for (name, filename, value) in invalid {
            let state = root.appendingPathComponent("manual-invalid-\(destination)-\(name)")
            let live = state.appendingPathComponent("automation")
            try writeJSON(value, live.appendingPathComponent(filename))
            let original = try treeHash(live)
            var rejected = false
            do { _ = try AutomationRetirement(stateRoot: state, destinationVersion: destination) } catch { rejected = true }
            try require(rejected && treeHash(live) == original, "Unknown manual-request evidence was accepted or modified")
        }
    }
}

private func automationAlignmentRetirementSelfTest(_ root: URL) throws {
    let requestID = "33333333-3333-4333-8333-333333333333"
    let presetID = "11111111-1111-4111-8111-111111111111"
    let records: [(String, [String: Any])] = [
        ("rules.json", ["version": 4, "globalEnabled": false, "autoUpdateLocation": false,
                        "activePresetID": presetID, "presets": [["id": presetID, "name": "Day", "rules": []]],
                        "alignmentRequest": ["id": requestID, "presetID": presetID, "requestedAt": 0]]),
        ("runtime.json", ["version": 3, "alignment": ["requestID": requestID, "presetID": presetID,
                                                      "phase": "unchanged", "updatedAt": 0]])
    ]
    for destination in ["0.12.2", "0.12.3", "0.13.0"] {
        for (index, recordValue) in records.enumerated() {
            for temporary in [false, true] {
                let state = root.appendingPathComponent("alignment-\(destination)-\(index)-\(temporary)")
                let live = state.appendingPathComponent("automation")
                let (name, value) = recordValue
                let filename = temporary ? ".\(name).11111111-1111-4111-8111-111111111111.tmp" : name
                try writeJSON(["version": 1, "registered": false], live.appendingPathComponent("service-state.json"))
                try writeJSON(value, live.appendingPathComponent(filename))
                let original = try treeHash(live)
                let record = root.appendingPathComponent("alignment-receipt-\(destination)-\(index)-\(temporary)")
                try fm.createDirectory(at: record, withIntermediateDirectories: true)
                let retirement = try AutomationRetirement(stateRoot: state, destinationVersion: destination)
                let shouldRetire = destination != "0.13.0"
                try require(retirement.needsStateRetirement == shouldRetire, "Incorrect alignment-state downgrade decision")
                let result = try retirement.park(in: record)
                if shouldRetire {
                    try require(result != nil && !exists(live) && treeHash(record.appendingPathComponent("automation-state")) == original,
                                "Alignment downgrade did not preserve the complete state")
                    try retirement.restore()
                } else { try require(result == nil, "Compatible alignment state was unnecessarily retired") }
                try require(try treeHash(live) == original, "Alignment downgrade changed preserved state bytes")
            }
        }
    }
}

private func automationHelperAuthorizationRetirementSelfTest(_ root: URL) throws {
    for destination in ["0.12.0", "0.12.1"] {
        for (name, global, automatic, retires) in [
            ("disabled", false, false, false), ("automatic-location", false, true, true),
            ("global-active", true, false, true)
        ] {
            let state = root.appendingPathComponent("helper-auth-\(destination)-\(name)")
            let live = state.appendingPathComponent("automation")
            try writeJSON(["version": 1, "registered": false], live.appendingPathComponent("service-state.json"))
            try writeJSON(["version": 3, "globalEnabled": global, "autoUpdateLocation": automatic,
                           "presets": [["name": "Preserve all rules", "rules": []]]], live.appendingPathComponent("rules.json"))
            try writeJSON(["version": 2, "locationState": ["status": "idle"]], live.appendingPathComponent("runtime.json"))
            try writeJSON(["version": 1], live.appendingPathComponent("manual-completed.json"))
            let hash = try treeHash(live)
            let record = root.appendingPathComponent("helper-auth-receipt-\(destination)-\(name)")
            try fm.createDirectory(at: record, withIntermediateDirectories: true)
            let retirement = try AutomationRetirement(stateRoot: state, destinationVersion: destination)
            try require(retirement.needsStateRetirement == retires, "Incorrect pre-recovery semantic downgrade decision")
            let result = try retirement.park(in: record)
            if retires {
                try require(result != nil && !exists(live) && treeHash(record.appendingPathComponent("automation-state")) == hash,
                            "Pre-recovery semantic downgrade did not preserve the complete settings")
                try retirement.restore()
            } else { try require(result == nil, "Disabled compatible state was unnecessarily retired") }
            try require(try treeHash(live) == hash, "Semantic downgrade modified preserved preset bytes")
        }
    }
}

private func automationLocationRetirementSelfTest(_ root: URL) throws {
    let records: [(String, String, [String: Any])] = [
        ("rules-v3", "rules.json", ["version": 3, "globalEnabled": false, "autoUpdateLocation": true, "presets": []]),
        ("runtime-v2", "runtime.json", ["version": 2, "locationState": ["status": "ready"]]),
        ("manual", "manual-request.json", ["version": 1, "requestID": "11111111-1111-4111-8111-111111111111"]),
        ("temporary-runtime", ".runtime.json.11111111-1111-4111-8111-111111111111.tmp", ["version": 2])
    ]
    for destination in ["0.11.0", "0.11.1"] {
        for (name, filename, value) in records {
            let state = root.appendingPathComponent("\(name)-\(destination)")
            let live = state.appendingPathComponent("automation")
            try writeJSON(["version": 1, "registered": false], live.appendingPathComponent("service-state.json"))
            try writeJSON(value, live.appendingPathComponent(filename))
            let original = try treeHash(live)
            let record = root.appendingPathComponent("receipt-\(name)-\(destination)")
            try fm.createDirectory(at: record, withIntermediateDirectories: true)
            let retirement = try AutomationRetirement(stateRoot: state, destinationVersion: destination)
            try require(retirement.needsStateRetirement, "Old agent accepted location/manual state")
            _ = try retirement.park(in: record)
            try require(!exists(live) && treeHash(record.appendingPathComponent("automation-state")) == original,
                        "Location/manual downgrade did not preserve the entire state")
            try retirement.restore()
            try require(try treeHash(live) == original, "Location/manual rollback changed the restored bytes")
        }
    }
    let compatible = root.appendingPathComponent("v2-preserved-by-0.11.1")
    try writeJSON(["version": 2, "globalEnabled": false, "presets": []], compatible.appendingPathComponent("automation/rules.json"))
    try writeJSON(["version": 1], compatible.appendingPathComponent("automation/runtime.json"))
    do {
        let retirement = try AutomationRetirement(stateRoot: compatible, destinationVersion: "0.11.1")
        try require(!retirement.needsStateRetirement, "0.11.1 unnecessarily retired compatible v2 presets")
    }
    let manualLock = compatible.appendingPathComponent("automation/manual.lock")
    let descriptor = open(manualLock.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
    try require(descriptor >= 0, "Could not create isolated manual lease")
    defer { close(descriptor) }
    try require(flock(descriptor, LOCK_EX | LOCK_NB) == 0, "Could not hold isolated manual lease")
    var blocked = false
    do { _ = try AutomationRetirement(stateRoot: compatible, destinationVersion: "0.11.1") } catch { blocked = true }
    try require(blocked, "Downgrade accepted active manual selection")
}

private func automationPresetRetirementSelfTest(_ root: URL) throws {
    let rulesV1: [String: Any] = ["version": 1, "globalEnabled": false, "rules": []]
    let rulesV2: [String: Any] = ["version": 2, "globalEnabled": false, "activePresetID": "11111111-1111-4111-8111-111111111111",
        "presets": [["id": "11111111-1111-4111-8111-111111111111", "name": "Day", "rules": []],
                    ["id": "22222222-2222-4222-8222-222222222222", "name": "Night", "rules": []]]]
    func state(_ name: String, rules: [String: Any]) throws -> URL {
        let directory = root.appendingPathComponent(name)
        try writeJSON(rules, directory.appendingPathComponent("automation/rules.json"))
        try writeJSON(["version": 1, "registered": false], directory.appendingPathComponent("automation/service-state.json"))
        return directory
    }
    let compatible = try state("v1-compatible", rules: rulesV1)
    let original = try treeHash(compatible.appendingPathComponent("automation"))
    do {
        let guardState = try AutomationRetirement(stateRoot: compatible, destinationVersion: "0.11.0")
        try require(!guardState.needsStateRetirement, "0.11.0 unnecessarily retired compatible v1 rules")
        try require(try guardState.park(in: root.appendingPathComponent("unused-v1-receipt")) == nil, "Compatible rules created a retirement receipt")
        try guardState.finish()
    }
    try require(try treeHash(compatible.appendingPathComponent("automation")) == original, "Compatible v1 state changed")
    let presets = try state("v2-presets", rules: rulesV2)
    let presetsHash = try treeHash(presets.appendingPathComponent("automation"))
    let record = root.appendingPathComponent("v2-receipt")
    try fm.createDirectory(at: record, withIntermediateDirectories: true)
    do {
        let retirement = try AutomationRetirement(stateRoot: presets, destinationVersion: "0.11.0")
        try require(retirement.needsStateRetirement, "0.11.0 accepted live v2 preset rules")
        _ = try retirement.park(in: record)
        try require(!exists(presets.appendingPathComponent("automation")), "Old agent can still read v2 rules")
        try require(try treeHash(record.appendingPathComponent("automation-state")) == presetsHash, "Inactive presets were lost from backup")
        try retirement.restore()
    }
    try require(try treeHash(presets.appendingPathComponent("automation")) == presetsHash, "Failed v2 downgrade did not restore exact state")
    for name in ["rules.lock", "runtime.lock"] {
        let lock = presets.appendingPathComponent("automation/" + name)
        let descriptor = open(lock.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        try require(descriptor >= 0, "Could not create preset lock fixture")
        try require(flock(descriptor, LOCK_EX | LOCK_NB) == 0, "Could not lock preset fixture")
        var blocked = false
        do { _ = try AutomationRetirement(stateRoot: presets, destinationVersion: "0.11.0") } catch { blocked = true }
        close(descriptor)
        try require(blocked, "Downgrade accepted active \(name)")
    }
    do {
        let guardState = try AutomationRetirement(stateRoot: compatible, destinationVersion: "0.11.0")
        try writeJSON(rulesV2, compatible.appendingPathComponent("automation/rules.json"))
        var blocked = false
        do { _ = try guardState.park(in: root.appendingPathComponent("raced-v2-receipt")) } catch { blocked = true }
        try require(blocked && exists(compatible.appendingPathComponent("automation/rules.json")), "Downgrade missed a concurrent v1-to-v2 save")
    }
    let journal = presets.appendingPathComponent("backups/txn-fixture/journal.json")
    for phase in ["prepared", "applying", "rolling_back"] {
        try writeJSON(["version": 5, "operation": "activate", "phase": phase], journal)
        var blocked = false
        do { _ = try AutomationRetirement(stateRoot: presets, destinationVersion: "0.11.0") } catch { blocked = true }
        try require(blocked, "Preset downgrade accepted a pending v5 transaction")
    }
    try writeJSON(["version": 5, "operation": "activate", "phase": "committed"], journal)
    do { _ = try AutomationRetirement(stateRoot: presets, destinationVersion: "0.11.0") }
    try require(exists(journal), "Compatible terminal journal was removed")
    try writeJSON(["version": 6, "operation": "future", "phase": "committed"], journal)
    var futureBlocked = false
    do { _ = try AutomationRetirement(stateRoot: presets, destinationVersion: "0.11.0") } catch { futureBlocked = true }
    try require(futureBlocked, "Downgrade accepted a future journal version")
}

private func checkJournalIdentityAndLateMedia(_ root: URL) throws {
    for folder in ["backups", "cleanup"] {
        let invalid: [(Any, String)] = [(true, "rename"), (0, "rename"), (1, "activate"), (2, "reorder"),
                                         (3, "rename"), (4, "uninstall"), (7, "repair"), (11, "catalog_upgrade")]
        for (version, operation) in invalid {
            let state = root.appendingPathComponent(UUID().uuidString)
            try writeJSON(["version": version, "operation": operation, "phase": "committed"],
                          state.appendingPathComponent(folder + "/txn-invalid/journal.json"))
            let accepted = (try? AutomationRetirement(stateRoot: state, destinationVersion: "0.21.0")) != nil
            try require(!accepted, "Accepted incompatible journal operation or version")
        }
    }
    let stagingRoot = root.appendingPathComponent("active-encoding")
    let staged = stagingRoot.appendingPathComponent("backups/txn-encode-fixture")
    try fm.createDirectory(at: staged, withIntermediateDirectories: true)
    let lease = open(staged.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    try require(lease >= 0, "Fixture staging directory unavailable")
    defer { close(lease) }
    try require(flock(lease, LOCK_EX | LOCK_NB) == 0, "Fixture could not lock staging")
    let activeAccepted = (try? AutomationRetirement(stateRoot: stagingRoot, destinationVersion: "0.21.0")) != nil
    try require(!activeAccepted, "Replacement allowed an active encoder")
    _ = flock(lease, LOCK_UN)
    _ = try AutomationRetirement(stateRoot: stagingRoot, destinationVersion: "0.21.0")
    let state = root.appendingPathComponent("media-appearing-before-park")
    try fm.createDirectory(at: state, withIntermediateDirectories: true)
    let prepared = try AutomationRetirement(stateRoot: state, destinationVersion: "0.15.2")
    try fm.createDirectory(at: state.appendingPathComponent("managed-media"), withIntermediateDirectories: true)
    var rejected = false
    do { _ = try prepared.park(in: root.appendingPathComponent("late-receipt")) } catch { rejected = true }
    try require(rejected, "Newly created protected media escaped downgrade checks")
}
