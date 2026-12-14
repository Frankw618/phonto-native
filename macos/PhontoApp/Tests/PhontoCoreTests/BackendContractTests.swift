import Foundation
import Testing
@testable import PhontoCore

@Test func sharedWireFixturesDecodeAndValidateEachCommand() throws {
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { root.deleteLastPathComponent() }
    let directory = root.appendingPathComponent("tests/fixtures/protocol")
    let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
    var validatedCommands: Set<BackendCommand> = []
    for file in files {
        let event = try BackendEvent.decode(Data(contentsOf: file))
        guard event.type == "result" else { continue }
        let command = try #require(event.command.flatMap(BackendCommand.init(rawValue:)))
        var arguments = [command.executableArgument]
        if command == .check, let ticket = event.previewID { arguments += ["--preview-id", ticket] }
        if command == .restore {
            arguments += [try #require(event.restoredID ?? event.backupID)]
            if event.status == "planned" { arguments.append("--dry-run") }
        } else if command == .remove || command == .rename { arguments.append(try #require(event.assetID)) }
        else if command == .activate {
            arguments.append(try #require(event.assetID))
            if event.status == "planned" { arguments.append("--dry-run") }
        }
        else if command == .adopt {
            arguments.append(try #require(event.assetID))
            if event.status == "planned" { arguments.append("--dry-run") } else { arguments += ["--plan-token", "fixture-plan-token"] }
        }
        if command == .reorder && event.status == "planned" { arguments.append("--dry-run") }
        if [.cleanup, .uninstall, .finalizeUninstall, .resources, .catalogUpgrade].contains(command), event.status == "planned" { arguments.append("--dry-run") }
        try event.validated(for: command, arguments: arguments)
        validatedCommands.insert(command)
    }
    for command in BackendCommand.allCases {
        #expect(validatedCommands.contains(command), "Missing decoded and validated result fixture for \(command.rawValue)")
    }
}

private actor ContractResponseBackend: WallpaperBackend {
    let response: BackendEvent
    private(set) var calls = 0
    init(_ response: BackendEvent) { self.response = response }
    func performRequest(_ arguments: [String], expectedCommand: String,
                        progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        calls += 1
        return response
    }
}

@Test func requiredCommandFieldsAndTargetMismatchAreRejected() async throws {
    let invalid = [
        (#"{"version":1,"type":"result","command":"list","items":[]}"#, BackendCommand.list, [String]()),
        (#"{"version":1,"type":"result","command":"probe","duration_seconds":6}"#, .probe, []),
        (#"{"version":1,"type":"result","command":"install","status":"imported"}"#, .install, []),
        (#"{"version":1,"type":"result","command":"remove","status":"removed","asset_id":"other"}"#, .remove, ["remove-lockscreen-wallpaper", "requested"]),
        (#"{"version":1,"type":"result","command":"restore","status":"restored","backup_id":"old"}"#, .restore, ["restore-lockscreen-backup", "latest"])
    ]
    for (json, command, arguments) in invalid {
        let event = try BackendEvent.decode(Data(json.utf8))
        #expect(throws: BackendFailure.self) { try event.validated(for: command, arguments: arguments) }
        let backend = ContractResponseBackend(event)
        let erased: any WallpaperBackend = backend
        let request = arguments.isEmpty ? [command.executableArgument] : arguments
        // The real transport and injected backends share this boundary; neither
        // raw strings nor concrete/existential dispatch may bypass it.
        await #expect(throws: BackendFailure.self) { try await backend.run(request, command: command) }
        await #expect(throws: BackendFailure.self) { try await backend.run(request, expectedCommand: command.rawValue) }
        await #expect(throws: BackendFailure.self) { try await erased.run(request, command: command) }
        await #expect(throws: BackendFailure.self) { try await erased.run(request, expectedCommand: command.rawValue) }
        #expect(await backend.calls == 4)
        await #expect(throws: BackendFailure.self) { try await backend.run(["unrelated-command"], command: command) }
        await #expect(throws: BackendFailure.self) { try await erased.run(["unrelated-command"], expectedCommand: command.rawValue) }
        await #expect(throws: BackendFailure.self) { try await erased.run(request, expectedCommand: "unknown") }
        #expect(await backend.calls == 4, "Invalid requests must fail before any transport work")
    }
}

private actor ProbeBackend: WallpaperBackend {
    var received: [String] = []
    func performRequest(_ arguments: [String], expectedCommand: String, progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        received = arguments
        return try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"probe","input_path":"/tmp/video.mp4","duration_seconds":6.0,"track_start_seconds":2.0,"display_width":1080,"display_height":1920,"source_id":"source","variant_id":"variant","exists":true,"future_field":42}"#.utf8))
    }
}

@Test func videoPreparationCentralizesMetadataAndKeepsTrackRelativeEditArguments() async throws {
    let backend = ProbeBackend()
    let service = VideoPreparationService(backend: backend)
    let video = try await service.probe(URL(fileURLWithPath: "/tmp/video.mp4"), edit: ClipEdit(start: 1, end: 4, speed: 0.5))
    #expect(video.duration == 6 && video.trackStart == 2)
    #expect(video.displayWidth == 1080 && video.displayHeight == 1920)
    #expect(video.variantID == "variant" && video.entryExists)
    #expect(await backend.received == ["probe-lockscreen-video", "/tmp/video.mp4", "--start", "1.0", "--end", "4.0", "--speed", "0.5", "--json"])
}

private func mutationResult(_ command: BackendCommand, _ status: String) throws -> BackendEvent {
    try BackendEvent.decode(JSONSerialization.data(withJSONObject: [
        "version": 1, "type": "result", "command": command.rawValue, "status": status,
        "asset_id": "fixture-id", "backup_id": "fixture-backup"
    ]))
}

@Test func dryRunSpellingInsideNamesAndOptionValuesIsNotAnOption() throws {
    for (command, status) in [(BackendCommand.install, "imported"), (.rename, "renamed")] {
        let ordinary = try mutationResult(command, status)
        let planned = try mutationResult(command, "planned")
        let arguments = [command.executableArgument, "fixture-id", "--name", "--dry-run", "--json"]
        try ordinary.validated(for: command, arguments: arguments)
        #expect(throws: BackendFailure.self) { try planned.validated(for: command, arguments: arguments) }
        try ordinary.validated(for: command, arguments: [command.executableArgument, "fixture-id", "--name=--dry-run", "--json"])
    }
    // Lexical classification only: Rust still validates numeric/enum values.
    let ordinary = try mutationResult(.install, "imported")
    for option in ["--start", "--end", "--speed", "--if-exists"] {
        try ordinary.validated(for: .install, arguments: [BackendCommand.install.executableArgument, "fixture-id", option, "--dry-run"])
    }
    try ordinary.validated(for: .install, arguments: [BackendCommand.install.executableArgument, "fixture-id", "--", "--dry-run"])
}

@Test func actualDryRunAcceptsOnlyPlansOrVerifiedNoOpResults() throws {
    for command in [BackendCommand.install, .remove, .rename] {
        // The display name itself looks like a value-taking option; do not
        // mistake it for another option and swallow the following real flag.
        let arguments = [command.executableArgument, "fixture-id"] +
            (command == .remove ? [] : ["--name", "--name"]) + ["--dry-run", "--json"]
        try mutationResult(command, "planned").validated(for: command, arguments: arguments)
        let wrote = command == .install ? "imported" : command == .remove ? "removed" : "renamed"
        #expect(throws: BackendFailure.self) { try mutationResult(command, wrote).validated(for: command, arguments: arguments) }
        if command != .remove {
            let noOp = command == .install ? "skipped" : "unchanged"
            try mutationResult(command, noOp).validated(for: command, arguments: arguments)
        }
    }
    let arguments = [BackendCommand.restore.executableArgument, "fixture-backup", "--dry-run"]
    try mutationResult(.restore, "planned").validated(for: .restore, arguments: arguments)
    #expect(throws: BackendFailure.self) { try mutationResult(.restore, "restored").validated(for: .restore, arguments: arguments) }
}

@Test func mutationStatusTableRejectsOtherCommandsAppliedStatesEvenWithACompleteReport() throws {
    let cases: [(command: BackendCommand, planned: [String], applied: [String])] = [
        (.remove, ["planned"], ["removed"]),
        (.rename, ["planned", "unchanged"], ["renamed", "unchanged"]),
        (.cleanup, ["planned"], ["cleaned", "partial"]),
        (.uninstall, ["planned"], ["uninstalled", "restored", "partial"]),
        (.finalizeUninstall, ["planned"], ["finalized", "partial"])
    ]
    let statuses = ["planned", "removed", "renamed", "unchanged", "cleaned", "partial", "uninstalled",
                    "restored", "finalized", "imported", "updated", "skipped", "reordered", "adopted", "unknown", ""]
    let report: [String: Any] = ["plan_token": "fixture-plan-token", "managed_count": 1, "managed_bytes": 1,
                               "backup_bytes": 0, "legacy_bytes": 0, "reclaimable_bytes": 1, "retained_bytes": 0,
                               "items": [], "blockers": [], "cleanup_pending": false]
    for entry in cases {
        for dryRun in [false, true] {
            var arguments = [entry.command.executableArgument]
            if entry.command == .remove || entry.command == .rename { arguments.append("fixture-id") }
            if entry.command == .rename { arguments += ["--name", "Fixture name"] }
            if dryRun { arguments.append("--dry-run") }
            else if [.cleanup, .uninstall, .finalizeUninstall].contains(entry.command) {
                arguments += ["--plan-token", "fixture-plan-token"]
            }
            arguments.append("--json")
            try entry.command.validateRequest(arguments)
            for status in statuses {
                // Decode outside the rejection assertion. Every command gets a
                // matching asset and complete report, leaving only status invalid.
                let event = try BackendEvent.decode(JSONSerialization.data(withJSONObject: [
                    "version": 1, "type": "result", "command": entry.command.rawValue, "status": status,
                    "asset_id": "fixture-id", "backup_id": NSNull(), "report": report
                ]))
                if (dryRun ? entry.planned : entry.applied).contains(status) {
                    try event.validated(for: entry.command, arguments: arguments)
                } else {
                    #expect(throws: BackendFailure.self) { try event.validated(for: entry.command, arguments: arguments) }
                }
            }
        }
    }
}


@Test func reorderContractAcceptsOnlyMatchingDryRunStatusAndOptionalOrderDecodes() throws {
    let ids = ["one", "two"]
    #expect(BackendArguments.reorder(ids: ids) == ["reorder-lockscreen-wallpapers", "one", "two", "--json"])
    #expect(BackendArguments.reorder(ids: ids, dryRun: true) == ["reorder-lockscreen-wallpapers", "one", "two", "--dry-run", "--json"])
    for dryRun in [false, true] {
        let args = BackendArguments.reorder(ids: ids, dryRun: dryRun)
        try mutationResult(.reorder, dryRun ? "planned" : "reordered").validated(for: .reorder, arguments: args)
        try mutationResult(.reorder, "unchanged").validated(for: .reorder, arguments: args)
        #expect(throws: BackendFailure.self) {
            try mutationResult(.reorder, dryRun ? "reordered" : "planned").validated(for: .reorder, arguments: args)
        }
    }
    let base: [String: Any] = ["id": "one", "name": "one", "resource_state": "ready", "selection": "unknown", "can_delete": false]
    let legacy = try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: base))
    #expect(legacy.preferredOrder == nil)
    var ordered = base; ordered["preferred_order"] = 42
    let item = try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: ordered))
    #expect(item.preferredOrder == 42)
}

@Test func adoptContractBindsPreviewTokenStatusAndAssetToTheRequest() throws {
    let id = "8D01CF00-F969-595A-BDCD-33F13EEAE052"
    #expect(BackendArguments.adoptOwnership(id: id, dryRun: true) == ["adopt-lockscreen-ownership", id, "--dry-run", "--json"])
    #expect(BackendArguments.adoptOwnership(id: id, dryRun: false, planToken: "token") == ["adopt-lockscreen-ownership", id, "--plan-token", "token", "--json"])
    func result(_ status: String, token: Any = NSNull(), asset: String = id) throws -> BackendEvent {
        try BackendEvent.decode(JSONSerialization.data(withJSONObject: [
            "version": 1, "type": "result", "command": "adopt", "status": status, "asset_id": asset, "plan_token": token,
            "recorded": ["video_bytes": 52428800, "thumbnail_bytes": NSNull()], "current": ["video_bytes": 52428800, "thumbnail_bytes": 68034], "changed": true
        ]))
    }
    let preview = BackendArguments.adoptOwnership(id: id, dryRun: true)
    let apply = BackendArguments.adoptOwnership(id: id, dryRun: false, planToken: "token")
    let planned = try result("planned", token: "token").validated(for: .adopt, arguments: preview)
    #expect(planned.planToken == "token" && planned.changed == true)
    #expect(planned.ownershipRecorded?.videoBytes == 52428800 && planned.ownershipRecorded?.thumbnailBytes == nil)
    #expect(planned.ownershipCurrent?.thumbnailBytes == 68034)
    #expect(planned.ownershipRecorded?.totalBytes == 52428800)
    #expect(planned.ownershipCurrent?.totalBytes == 52496834)
    #expect(throws: BackendFailure.self) { try result("planned").validated(for: .adopt, arguments: preview) }
    #expect(throws: BackendFailure.self) { try result("adopted", token: "token").validated(for: .adopt, arguments: preview) }
    try result("adopted").validated(for: .adopt, arguments: apply)
    #expect(throws: BackendFailure.self) { try result("planned", token: "token").validated(for: .adopt, arguments: apply) }
    #expect(throws: BackendFailure.self) { try result("adopted", asset: "other").validated(for: .adopt, arguments: apply) }
}

@Test func ownershipEvidenceRejectsOverflowDuringDecoding() throws {
    let invalid = [
        #"{"video_bytes":18446744073709551615,"thumbnail_bytes":1}"#,
        #"{"video_bytes":1,"thumbnail_bytes":18446744073709551615}"#,
        #"{"video_bytes":9223372036854775808,"thumbnail_bytes":9223372036854775808}"#
    ]
    for json in invalid {
        // Decode only: never evaluate an unchecked total on rejected input.
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(OwnershipEvidence.self, from: Data(json.utf8))
        }
    }
}

@Test func ownershipEvidencePreservesOptionalSizesAndAcceptsExactTotalLimit() throws {
    let supported: [(String, UInt64?, UInt64?, UInt64)] = [
        (#"{}"#, nil, nil, 0),
        (#"{"video_bytes":null,"thumbnail_bytes":null}"#, nil, nil, 0),
        (#"{"video_bytes":42}"#, 42, nil, 42),
        (#"{"thumbnail_bytes":7}"#, nil, 7, 7),
        (#"{"video_bytes":null,"thumbnail_bytes":7}"#, nil, 7, 7),
        (#"{"video_bytes":42,"thumbnail_bytes":null}"#, 42, nil, 42),
        (#"{"video_bytes":0,"thumbnail_bytes":0}"#, 0, 0, 0),
        (#"{"video_bytes":42,"thumbnail_bytes":7,"future_field":true}"#, 42, 7, 49),
        (#"{"video_bytes":18446744073709551614,"thumbnail_bytes":1}"#, 18446744073709551614, 1, UInt64.max),
        (#"{"video_bytes":18446744073709551615}"#, UInt64.max, nil, UInt64.max),
        (#"{"video_bytes":null,"thumbnail_bytes":18446744073709551615}"#, nil, UInt64.max, UInt64.max)
    ]
    for (json, videoBytes, thumbnailBytes, totalBytes) in supported {
        let evidence = try JSONDecoder().decode(OwnershipEvidence.self, from: Data(json.utf8))
        #expect(evidence.videoBytes == videoBytes)
        #expect(evidence.thumbnailBytes == thumbnailBytes)
        #expect(evidence.totalBytes == totalBytes)
    }
}

@Test func backendEventsRejectOverflowingOwnershipEvidence() throws {
    for field in ["recorded", "current"] {
        let json = #"{"version":1,"type":"result","command":"adopt","\#(field)":{"video_bytes":18446744073709551615,"thumbnail_bytes":1}}"#
        #expect(throws: DecodingError.self) { _ = try BackendEvent.decode(Data(json.utf8)) }
    }
}

@Test func ownershipStateAndOrphanBytesDefaultForOlderHelpers() throws {
    let base: [String: Any] = ["id": "one", "name": "one", "resource_state": "ready", "selection": "not_selected", "can_delete": true]
    let legacy = try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: base))
    #expect(!legacy.ownershipChanged)
    var drifted = base; drifted["ownership_changed"] = true; drifted["can_delete"] = false; drifted["delete_block_reason"] = "unsafe_entry"
    let item = try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: drifted))
    #expect(item.ownershipChanged && !item.canDelete)
    let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as? [String: Any]
    #expect(encoded?["ownership_changed"] as? Bool == true)
    let report: [String: Any] = ["plan_token": "t", "managed_count": 1, "managed_bytes": 1, "backup_bytes": 0, "legacy_bytes": 0,
                                 "reclaimable_bytes": 0, "retained_bytes": 0, "items": [], "blockers": [], "cleanup_pending": false]
    #expect(try JSONDecoder().decode(MaintenanceReport.self, from: JSONSerialization.data(withJSONObject: report)).orphanBytes == 0)
    var orphans = report; orphans["orphan_bytes"] = 52496834
    #expect(try JSONDecoder().decode(MaintenanceReport.self, from: JSONSerialization.data(withJSONObject: orphans)).orphanBytes == 52496834)
}
