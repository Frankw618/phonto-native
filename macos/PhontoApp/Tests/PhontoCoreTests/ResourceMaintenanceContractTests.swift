import Foundation
import Testing
@testable import PhontoCore

private func resourceContractObject(status: String = "planned") -> [String: Any] {
    ["version": 1, "type": "result", "command": "resources", "status": status,
     "report": ["plan_token": "reviewed-token", "protect_count": 1, "repair_count": 1,
        "unavailable_count": 1, "blocked_count": 0, "durable_bytes": 8_000_000_000,
        "completed_count": status == "completed" ? 2 : 0,
        "items": [
            ["id": "one", "name": "Ready", "action": "protect", "bytes": 4_000_000_000],
            ["id": "two", "name": "Missing", "action": "repair", "bytes": 3_000_000_000],
            ["id": "three", "name": "Unavailable", "action": "unavailable", "bytes": 0]
        ]] as [String: Any]]
}

@Test func resourcesContractPreservesScopeAndRejectsWrongPhaseOrIDs() throws {
    let previewArguments = BackendArguments.maintainResources(ids: ["one", "two", "three"], dryRun: true)
    #expect(previewArguments == ["maintain-lockscreen-resources", "one", "two", "three", "--dry-run", "--json"])
    let preview = try BackendEvent.decode(JSONSerialization.data(withJSONObject: resourceContractObject()))
    try preview.validated(for: .resources, arguments: previewArguments)
    #expect(preview.report == nil)
    #expect(preview.resourceReport?.writeBytes == 7_000_000_000)
    #expect(preview.resourceReport?.canConfirm == true)
    let confirmArguments = BackendArguments.maintainResources(ids: ["one", "two", "three"], dryRun: false, planToken: "reviewed-token")
    #expect(confirmArguments == ["maintain-lockscreen-resources", "one", "two", "three", "--plan-token", "reviewed-token", "--json"])
    #expect(throws: BackendFailure.self) { try preview.validated(for: .resources, arguments: confirmArguments) }
    #expect(throws: BackendFailure.self) {
        try preview.validated(for: .resources, arguments: BackendArguments.maintainResources(ids: ["other"], dryRun: true))
    }
    let complete = try BackendEvent.decode(JSONSerialization.data(withJSONObject: resourceContractObject(status: "completed")))
    try complete.validated(for: .resources, arguments: confirmArguments)
    #expect(throws: BackendFailure.self) { try complete.validated(for: .resources, arguments: previewArguments) }
}

@Test func resourcesContractRejectsInconsistentAndUnboundedPlans() throws {
    for change in [
        ["protect_count": -1], ["repair_count": 2], ["blocked_count": 1], ["plan_token": " "], ["completed_count": -1], ["completed_count": 3], ["failure": " "],
        ["items": [["id": "one", "name": "Future", "action": "future", "bytes": 0]]],
        ["items": [["id": "same", "name": "One", "action": "protect", "bytes": 1],
                   ["id": "same", "name": "Two", "action": "repair", "bytes": 1],
                   ["id": "three", "name": "Three", "action": "unavailable", "bytes": 0]]],
        ["items": [["id": "one", "name": "One", "action": "protect", "bytes": UInt64.max],
                   ["id": "two", "name": "Two", "action": "repair", "bytes": 1],
                   ["id": "three", "name": "Three", "action": "unavailable", "bytes": 0]]]
    ] as [[String: Any]] {
        var object = resourceContractObject()
        var report = try #require(object["report"] as? [String: Any])
        report.merge(change) { _, new in new }; object["report"] = report
        #expect(throws: (any Error).self) {
            try BackendEvent.decode(JSONSerialization.data(withJSONObject: object))
        }
    }
}

@Test func resourcesPartialOutcomeRequiresCommittedWorkAndFailureDetails() throws {
    var object = resourceContractObject(status: "partial")
    var report = try #require(object["report"] as? [String: Any])
    report["completed_count"] = 1; report["failure"] = "A later synthetic file changed."
    object["report"] = report
    let arguments = BackendArguments.maintainResources(dryRun: false, planToken: "reviewed-token")
    try BackendEvent.decode(JSONSerialization.data(withJSONObject: object)).validated(for: .resources, arguments: arguments)
    for change in [["completed_count": 0], ["failure": NSNull()]] as [[String: Any]] {
        var invalid = report; invalid.merge(change) { _, new in new }; object["report"] = invalid
        let event = try BackendEvent.decode(JSONSerialization.data(withJSONObject: object))
        #expect(throws: BackendFailure.self) { try event.validated(for: .resources, arguments: arguments) }
    }
}

@Test func resourcesReloadWarningsRequireACommittedRepair() throws {
    let arguments = BackendArguments.maintainResources(dryRun: false, planToken: "reviewed-token")
    var object = resourceContractObject(status: "completed")
    object["reload_warning"] = "The synthetic player did not reload."
    try BackendEvent.decode(JSONSerialization.data(withJSONObject: object)).validated(for: .resources, arguments: arguments)
    var preview = resourceContractObject()
    preview["reload_warning"] = "A preview cannot reload playback."
    let previewEvent = try BackendEvent.decode(JSONSerialization.data(withJSONObject: preview))
    #expect(throws: BackendFailure.self) {
        try previewEvent.validated(for: .resources, arguments: BackendArguments.maintainResources(dryRun: true))
    }
    var report = try #require(object["report"] as? [String: Any])
    report["repair_count"] = 0; report["unavailable_count"] = 2; report["completed_count"] = 1
    var items = try #require(report["items"] as? [[String: Any]])
    items[1]["action"] = "unavailable"; items[1]["bytes"] = 0
    report["items"] = items; object["report"] = report
    let protectedOnly = try BackendEvent.decode(JSONSerialization.data(withJSONObject: object))
    #expect(throws: BackendFailure.self) { try protectedOnly.validated(for: .resources, arguments: arguments) }
}

@Test func resourcesListFieldsAreAdditiveButNeverGrantRepairForAnUnsafeEntry() throws {
    let legacy = try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"list","items":[{"id":"one","name":"Legacy","resource_state":"missing","selection":"unknown","can_delete":false}],"backend_state":"ready","capabilities":{"activation_v1":true}}"#.utf8))
    #expect(legacy.items?.first?.protectionState == nil)
    #expect(legacy.items?.first?.durableBytes == nil)
    #expect(legacy.items?.first?.canRepair == false)
    #expect(legacy.capabilities?.resourceMaintenanceV1 == false)
    for state in ["ready", "unsafe"] {
        let object: [String: Any] = ["version": 1, "type": "result", "command": "list", "backend_state": "ready",
            "items": [["id": "one", "name": "Unsafe repair", "resource_state": state, "selection": "unknown",
                       "can_delete": false, "protection_state": "protected", "can_repair": true, "durable_bytes": 4_000_000_000]]]
        let event = try BackendEvent.decode(JSONSerialization.data(withJSONObject: object))
        #expect(throws: BackendFailure.self) { try event.validated(for: .list) }
    }
}

@Test func resourcesCopyExplainsRealActionsInBothLanguages() {
    #expect(L10n.plural("resources.missing_count", 1, language: .english) == "1 wallpaper has missing playback files.")
    #expect(L10n.plural("resources.missing_count", 2, language: .english) == "2 wallpapers have missing playback files.")
    #expect(L10n.plural("resources.unprotected_count", 2, language: .simplifiedChinese) == "2 个壁纸尚无恢复副本。")
    #expect(L10n.text("resources.confirm_restore", language: .english) == "Restore Files")
    #expect(L10n.text("resources.confirm_restore", language: .simplifiedChinese) == "恢复文件")
}

@Test func resourcesAutomationEligibilityIncludesOnlyVerifiedRepairableMissingTargets() throws {
    for (state, protection, repairable, changed, expected) in [
        ("ready", "unprotected", false, false, true),
        ("missing", "protected", true, false, true),
        ("missing", "protected", false, false, false),
        ("missing", "unavailable", true, false, false),
        ("missing", "protected", true, true, false),
        ("unsafe", "protected", true, false, false)
    ] {
        let object: [String: Any] = ["id": "one", "name": "Synthetic target", "resource_state": state,
            "protection_state": protection, "can_repair": repairable, "ownership_changed": changed,
            "video_path": "/synthetic/one.mov", "selection": "not_selected", "can_delete": false]
        let item = try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(item.isAvailableAsAutomationTarget == expected)
    }
}

@Test func resourcesCombinedStorageRejectsOverflow() throws {
    let object: [String: Any] = ["id": "one", "name": "Synthetic", "resource_state": "ready", "selection": "not_selected",
        "can_delete": true, "storage": ["video_bytes": UInt64.max, "thumbnail_bytes": 0, "reclaimable_bytes": UInt64.max],
        "durable_bytes": 1]
    #expect(throws: (any Error).self) {
        try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: object))
    }
}

@Test func resourcesUnknownRecoverySizeCannotBecomeAKnownCombinedTotal() throws {
    let base: [String: Any] = ["id": "one", "name": "Synthetic", "resource_state": "ready", "selection": "not_selected",
        "can_delete": false, "storage": ["video_bytes": 800, "thumbnail_bytes": 200, "reclaimable_bytes": 1000]]
    for protection in ["unsafe", "future_state"] {
        var object = base; object["protection_state"] = protection; object["durable_bytes"] = NSNull()
        let item = try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(item.totalManagedBytes == nil && item.totalReclaimableBytes == nil && item.formattedManagedSize == nil)
    }
    let legacy = try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: base))
    #expect(legacy.totalManagedBytes == 1000 && legacy.totalReclaimableBytes == 1000)
    var protected = base; protected["protection_state"] = "protected"; protected["durable_bytes"] = 3000
    let item = try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: protected))
    #expect(item.totalManagedBytes == 4000 && item.totalReclaimableBytes == 4000)
}
