import Foundation
import Testing
@testable import PhontoCore

@Test func catalogCompatibilityAcceptsOnlyReviewedVersionEvidence() throws {
    let reviewed: [(Int, Int, String, Bool)] = [
        (1, 1, "compatible", false), (2, 1, "compatible", false),
        (2, 2, "compatible", false), (3, 3, "compatible", false),
        (1, 2, "upgrade_required", true), (2, 3, "upgrade_required", true)
    ]
    for (local, system, state, canUpgrade) in reviewed {
        let object: [String: Any] = ["state": state, "local_version": local,
            "system_version": system, "can_upgrade": canUpgrade]
        let compatibility = try JSONDecoder().decode(CatalogCompatibility.self,
            from: JSONSerialization.data(withJSONObject: object))
        #expect(compatibility.permitsActivation == (state == "compatible"))
        #expect(compatibility.canUpgrade == canUpgrade)
    }
    for (local, system) in [(1, 3), (3, 1), (3, 2), (3, 4), (4, 4)] {
        for state in ["compatible", "upgrade_required"] {
            let object: [String: Any] = ["state": state, "local_version": local,
                "system_version": system, "can_upgrade": state == "upgrade_required"]
            #expect(throws: (any Error).self) {
                try JSONDecoder().decode(CatalogCompatibility.self, from: JSONSerialization.data(withJSONObject: object))
            }
        }
    }
}

@Test func catalogCompatibilityRejectsContradictoryUpgradeEvidence() throws {
    for (state, system, canUpgrade) in [("compatible", 2, true), ("upgrade_required", 3, false)] {
        let object: [String: Any] = ["version": 1, "type": "result", "command": "list", "items": [],
            "backend_state": "ready", "capabilities": ["catalog_upgrade_v1": true],
            "catalog_compatibility": ["state": state, "local_version": 2, "system_version": system, "can_upgrade": canUpgrade]]
        #expect(throws: (any Error).self) {
            try BackendEvent.decode(JSONSerialization.data(withJSONObject: object)).validated(for: .list)
        }
    }
}

@Test func catalogCompatibilityLegacyAndFutureStatesNeverAuthorizeActivation() throws {
    let legacy = try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"list","backend_state":"ready","items":[]}"#.utf8))
    try legacy.validated(for: .list)
    #expect(legacy.catalogCompatibility == nil)
    #expect(!(legacy.catalogCompatibility ?? .unknown).permitsActivation)
    for state in ["unknown", "unsupported", "future_state"] {
        let value: [String: Any] = ["state": state, "can_upgrade": false]
        let compatibility = try JSONDecoder().decode(CatalogCompatibility.self, from: JSONSerialization.data(withJSONObject: value))
        #expect(!compatibility.permitsActivation && !compatibility.canUpgrade)
    }
}

@Test(arguments: [1, 2])
func catalogUpgradeContractPinsReviewPhaseAndPreservesCommitWarnings(fromVersion: Int) throws {
    let toVersion = fromVersion + 1
    let preview = BackendArguments.upgradeCatalog(dryRun: true)
    let apply = BackendArguments.upgradeCatalog(dryRun: false, planToken: "synthetic-token")
    #expect(preview == ["upgrade-lockscreen-catalog", "--dry-run", "--json"])
    #expect(apply == ["upgrade-lockscreen-catalog", "--plan-token", "synthetic-token", "--json"])
    for status in ["planned", "upgraded", "unchanged"] {
        var object: [String: Any] = ["version": 1, "type": "result", "command": "catalog_upgrade", "status": status,
            "report": ["plan_token": "synthetic-token", "from_version": status == "unchanged" ? toVersion : fromVersion,
                "to_version": toVersion, "managed_count": 40, "changes_required": status != "unchanged"]]
        if status == "upgraded" { object["backup_id"] = "txn-synthetic"; object["reload_warning"] = "Synthetic reload did not finish." }
        let event = try BackendEvent.decode(JSONSerialization.data(withJSONObject: object))
        try event.validated(for: .catalogUpgrade, arguments: status == "planned" ? preview : apply)
        #expect(event.catalogUpgradeReport?.managedCount == 40 && event.report == nil && event.resourceReport == nil)
        if status == "unchanged" {
            try event.validated(for: .catalogUpgrade, arguments: preview)
        } else {
            #expect(throws: BackendFailure.self) {
                try event.validated(for: .catalogUpgrade, arguments: status == "planned" ? apply : preview)
            }
        }
    }
}

@Test func catalogUpgradeContractRejectsUnsupportedMigrationAndFalseCommitEvidence() throws {
    let report: [String: Any] = ["plan_token": "synthetic-token", "from_version": 1, "to_version": 2,
        "managed_count": 40, "changes_required": true]
    for changes in [["from_version": 1, "to_version": 3], ["from_version": 3, "to_version": 4],
                    ["from_version": 3, "to_version": 2], ["plan_token": " "], ["managed_count": -1],
                    ["changes_required": false]] as [[String: Any]] {
        let invalid = report.merging(changes) { _, new in new }
        #expect(throws: (any Error).self) { try JSONDecoder().decode(CatalogUpgradeReport.self, from: JSONSerialization.data(withJSONObject: invalid)) }
    }
    let object: [String: Any] = ["version": 1, "type": "result", "command": "catalog_upgrade", "status": "upgraded", "report": report]
    let event = try BackendEvent.decode(JSONSerialization.data(withJSONObject: object))
    #expect(throws: BackendFailure.self) { try event.validated(for: .catalogUpgrade, arguments: BackendArguments.upgradeCatalog(dryRun: false, planToken: "synthetic-token")) }
}
