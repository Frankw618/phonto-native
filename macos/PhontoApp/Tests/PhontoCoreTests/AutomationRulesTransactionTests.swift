import Foundation
import Testing
@testable import PhontoCore

private let transactionTarget = "11111111-0000-5000-8000-000000000001"
private let transactionOther = "ABCDEFAB-CDEF-5ABC-8DEF-ABCDEFABCDEF"
private let transactionStart = Date(timeIntervalSince1970: 1_792_300_000)
private enum TransactionFixtureError: Error { case operationFailed }

private struct RulesTransactionFixture {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("phonto-rules-transaction-\(UUID())")
    var store: AutomationStore { AutomationStore(directory: root.appendingPathComponent("automation")) }
    var control: AutomationControl { AutomationControl(rootURL: store.directory) }

    func seed() throws -> AutomationDocument {
        let document = AutomationDocument(globalEnabled: true, activatedAt: transactionStart,
            location: AutomationLocation(latitude: 0, longitude: 0, timeZoneIdentifier: "GMT",
                capturedAt: transactionStart, source: .manual), rules: [
                AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: transactionTarget, activatedAt: transactionStart),
                AutomationRule(trigger: .solarAltitude(degrees: -6, direction: .falling), targetID: transactionTarget,
                    activatedAt: transactionStart)])
        return try store.saveRules(document, expectedRevision: nil, now: transactionStart)
    }
    func dispose() { try? FileManager.default.removeItem(at: root) }
}

@MainActor private final class RulesTransactionGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        entered = true
        await withCheckedContinuation { continuation = $0 }
    }
    func waitForEntry() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !entered {
            guard ContinuousClock.now < deadline else { throw TransactionFixtureError.operationFailed }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
    func release() { continuation?.resume(); continuation = nil }
}

@Test @MainActor func rulesTransactionExcludesConfigurationWritersAcrossAwaitButAllowsRuntime() async throws {
    let fixture = RulesTransactionFixture(); defer { fixture.dispose() }
    let original = try fixture.seed(), gate = RulesTransactionGate()
    var escaped: AutomationRulesTransaction?
    let operation = Task { @MainActor in
        try await fixture.store.withRulesTransaction(expected: original) { transaction in
            escaped = transaction
            #expect(transaction.snapshot == original)
            var updated = original; updated.rules[0].targetID = transactionOther
            let saved = try transaction.save(updated, now: transactionStart.addingTimeInterval(60))
            await gate.wait()
            return saved
        }
    }
    try await gate.waitForEntry()
    #expect(throws: AutomationStoreError.lockUnavailable) {
        try fixture.store.saveRules(original, expectedRevision: original.revision)
    }
    #expect(throws: AutomationStoreError.lockUnavailable) {
        try fixture.store.withRulesSnapshot(expected: original) { true }
    }
    #expect(throws: AutomationStoreError.lockUnavailable) { try fixture.control.requestStop() }
    let runtime = try fixture.store.saveRuntime(AutomationRuntime(), expectedRevision: nil)
    #expect(try fixture.store.loadRuntime() == runtime)
    gate.release()
    let saved = try await operation.value
    #expect(try fixture.store.loadRules() == saved)
    #expect(throws: AutomationStoreError.self) { try escaped?.save(original) }
    _ = try fixture.store.saveRules(saved, expectedRevision: saved.revision)
}

@Test @MainActor func rulesTransactionCancellationWaitsForTheStartedOperationToDrain() async throws {
    let fixture = RulesTransactionFixture(); defer { fixture.dispose() }
    let original = try fixture.seed(), gate = RulesTransactionGate()
    let operation = Task { @MainActor in
        try await fixture.store.withRulesTransaction(expected: original) { transaction in
            await gate.wait() // Represents a backend whose natural exit must still be awaited.
            var updated = original; updated.presets[0].name = "Drained terminal outcome"
            return try transaction.save(updated, now: transactionStart.addingTimeInterval(60))
        }
    }
    try await gate.waitForEntry()
    operation.cancel()
    #expect(throws: AutomationStoreError.lockUnavailable) {
        try fixture.store.saveRules(original, expectedRevision: original.revision)
    }
    gate.release()
    let result = try await operation.value
    #expect(result.presets[0].name == "Drained terminal outcome")
    _ = try fixture.store.saveRules(result, expectedRevision: result.revision)
}

@Test @MainActor func rulesTransactionFailureKeepsCommittedRuleChangesAndReleasesLease() async throws {
    let fixture = RulesTransactionFixture(); defer { fixture.dispose() }
    let original = try fixture.seed()
    await #expect(throws: TransactionFixtureError.self) {
        try await fixture.store.withRulesTransaction(expected: original) { transaction in
            var updated = original; updated.rules[0].targetID = transactionOther
            try transaction.save(updated, now: transactionStart.addingTimeInterval(60))
            throw TransactionFixtureError.operationFailed
        }
    }
    let saved = try #require(try fixture.store.loadRules())
    #expect(saved.revision == original.revision + 1 && saved.rules[0].targetID == transactionOther)
    _ = try fixture.store.saveRules(saved, expectedRevision: saved.revision)
}

@Test @MainActor func rulesTransactionRejectsStaleFullSnapshotBeforeEnteringOperation() async throws {
    let fixture = RulesTransactionFixture(); defer { fixture.dispose() }
    let original = try fixture.seed()
    var wrongSnapshot = original; wrongSnapshot.presets[0].name = "Same revision, different reviewed data"
    var entered = false
    await #expect(throws: AutomationStoreError.revisionConflict) {
        try await fixture.store.withRulesTransaction(expected: wrongSnapshot) { _ in entered = true }
    }
    #expect(!entered)
    #expect(try fixture.store.loadRules() == original)
    _ = try fixture.store.saveRules(original, expectedRevision: original.revision)
}

@Test @MainActor func rulesTransactionSavePreservesOrdinaryNormalizationAndBaselineContracts() async throws {
    let fixture = RulesTransactionFixture(), comparison = RulesTransactionFixture()
    defer { fixture.dispose(); comparison.dispose() }
    let original = try fixture.seed()
    let parallelOriginal = try comparison.store.saveRules(original, expectedRevision: nil, now: transactionStart)
    #expect(parallelOriginal == original)
    try await fixture.store.withRulesTransaction(expected: original) { transaction in
        var updated = original
        updated.rules[0].targetID = transactionOther.lowercased()
        updated.location?.capturedAt = transactionStart.addingTimeInterval(30)
        updated.location?.label = "Metadata only"
        let instant = transactionStart.addingTimeInterval(60)
        let actual = try transaction.save(updated, now: instant)
        let expected = try comparison.store.saveRules(updated, expectedRevision: original.revision, now: instant)
        #expect(actual == expected && transaction.snapshot == actual)
        #expect(actual.rules[0].targetID == transactionOther && actual.rules[0].activatedAt == instant)
        #expect(actual.rules[1].activatedAt == original.rules[1].activatedAt)
        var renamed = actual; renamed.presets[0].name = "Name only"
        let second = try transaction.save(renamed, now: instant.addingTimeInterval(60))
        #expect(second.revision == actual.revision + 1 && second.rules == actual.rules)
    }
}

@Test @MainActor func rulesTransactionWithoutConfigurationDoesNotInventRules() async throws {
    let fixture = RulesTransactionFixture(); defer { fixture.dispose() }
    try await fixture.store.withRulesTransaction(expected: nil) { transaction in
        #expect(transaction.snapshot == nil)
        await Task.yield()
    }
    #expect(try fixture.store.loadRules() == nil)
    #expect(!FileManager.default.fileExists(atPath: fixture.store.directory.appendingPathComponent("rules.json").path))
}

@Test @MainActor func rulesTransactionRejectsSymlinkOrReplacedLeaseWithoutChangingRules() async throws {
    for replaceWhileHeld in [false, true] {
        let fixture = RulesTransactionFixture(); defer { fixture.dispose() }
        let original = try fixture.seed()
        let rulesURL = fixture.store.directory.appendingPathComponent("rules.json")
        let before = try Data(contentsOf: rulesURL)
        let lockURL = fixture.store.directory.appendingPathComponent("rules.lock")
        if replaceWhileHeld {
            try await fixture.store.withRulesTransaction(expected: original) { transaction in
                try FileManager.default.removeItem(at: lockURL)
                try Data().write(to: lockURL)
                #expect(throws: AutomationStoreError.unsafePath) { try transaction.save(original) }
            }
        } else {
            let outside = fixture.root.appendingPathComponent("untouched-lock")
            try Data("unchanged".utf8).write(to: outside)
            try FileManager.default.removeItem(at: lockURL)
            try FileManager.default.createSymbolicLink(at: lockURL, withDestinationURL: outside)
            await #expect(throws: AutomationStoreError.unsafePath) {
                try await fixture.store.withRulesTransaction(expected: original) { _ in Issue.record("Unsafe lease entered") }
            }
            #expect(try Data(contentsOf: outside) == Data("unchanged".utf8))
        }
        #expect(try Data(contentsOf: rulesURL) == before)
    }
}

@Test @MainActor func rulesTransactionRejectsDirectoryReplacementDuringSuspension() async throws {
    let fixture = RulesTransactionFixture(); defer { fixture.dispose() }
    let original = try fixture.seed()
    let moved = fixture.root.appendingPathComponent("original-automation")
    try await fixture.store.withRulesTransaction(expected: original) { transaction in
        await Task.yield()
        try FileManager.default.moveItem(at: fixture.store.directory, to: moved)
        try FileManager.default.createDirectory(at: fixture.store.directory, withIntermediateDirectories: false)
        #expect(throws: AutomationStoreError.unsafePath) { try transaction.save(original) }
    }
    #expect(try fixture.store.loadRules() == nil)
    #expect(try AutomationStore(directory: moved).loadRules() == original)
}

@Test @MainActor func rulesTransactionDoesNotOverwriteAnUncooperativeSameRevisionEdit() async throws {
    let fixture = RulesTransactionFixture(); defer { fixture.dispose() }
    let original = try fixture.seed()
    var external = original; external.presets[0].name = "External writer"
    try await fixture.store.withRulesTransaction(expected: original) { transaction in
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        let bytes = try encoder.encode(external)
        try bytes.write(to: fixture.store.directory.appendingPathComponent("rules.json"), options: .atomic)
        #expect(throws: AutomationStoreError.revisionConflict) { try transaction.save(original) }
    }
    #expect(try fixture.store.loadRules() == external)
}
