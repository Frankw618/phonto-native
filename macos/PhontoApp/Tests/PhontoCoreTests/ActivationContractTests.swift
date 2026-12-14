import Foundation
import Testing
@testable import PhontoCore

@Test func activationContractRequiresCompleteScopeAndHonestCommitStatus() throws {
    let id = "11111111-2222-4333-8444-555555555555"
    let base: [String: Any] = ["version": 1, "type": "result", "command": "activate", "status": "activated",
        "asset_id": id, "scope": "all_displays_and_spaces", "slots": ["desktop", "screen_saver"], "changed_nodes": 2]
    func decode(_ value: [String: Any]) throws -> BackendEvent {
        try BackendEvent.decode(JSONSerialization.data(withJSONObject: value))
    }
    try decode(base).validated(for: .activate, arguments: BackendArguments.activate(id: id))
    #expect(throws: BackendFailure.self) {
        try decode(base).validated(for: .activate, arguments: BackendArguments.activate(id: id, dryRun: true))
    }
    for (key, value) in [("scope", "current_space" as Any), ("slots", ["desktop"] as Any), ("changed_nodes", 0 as Any), ("asset_id", "other" as Any)] {
        var invalid = base; invalid[key] = value
        #expect(throws: BackendFailure.self) {
            try decode(invalid).validated(for: .activate, arguments: BackendArguments.activate(id: id))
        }
    }
    var committedWithWarning = base; committedWithWarning["reload_warning"] = "Synthetic reload warning"
    try decode(committedWithWarning).validated(for: .activate, arguments: BackendArguments.activate(id: id))
}
