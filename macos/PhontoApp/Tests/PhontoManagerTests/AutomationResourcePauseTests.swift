import Foundation
import PhontoCore
import Testing
@testable import PhontoManager

@MainActor private final class ResourcePauseService: AutomationServiceManaging {
    var status: AutomationServiceStatus = .enabled
    func enable() async throws { status = .enabled }
    @discardableResult func stopAndUnregister(timeout: Duration) async throws -> AutomationStopRequest? {
        status = .notRegistered
        return nil
    }
}

@Test(arguments: ["enable", "use", "resume", "restart"])
@MainActor func automationResourcePauseRequiresExplicitResumeIntentFromManager(_ action: String) async throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("phonto-resource-pause-ui-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AutomationStore(directory: root)
    let target = "11111111-0000-5000-8000-000000000001"
    let first = AutomationPreset(name: "First", rules: [AutomationRule(trigger: .daily(hour: 7, minute: 0), targetID: target)])
    let second = AutomationPreset(name: "Second", rules: [AutomationRule(trigger: .daily(hour: 8, minute: 0), targetID: target)])
    _ = try store.saveRules(AutomationDocument(globalEnabled: action != "enable", presets: [first, second],
        activePresetID: first.id), expectedRevision: nil)
    let recovery = AutomationResourceRecovery(phase: .paused, targetID: target,
        alignmentRequestID: nil, updatedAt: Date(), message: "Synthetic resource pause")
    _ = try store.saveRuntime(AutomationRuntime(resourceRecovery: recovery), expectedRevision: nil)
    let runtimeBytes = try Data(contentsOf: root.appendingPathComponent("runtime.json"))
    let service = ResourcePauseService()
    let model = AutomationViewModel(directory: root, service: service)
    model.refresh()
    model.agentRunning = true; model.agentUnavailable = false
    // Verified helper liveness must not paint a paused preset as Running.
    #expect(!model.isRunning)
    #expect(model.nextDescriptions().isEmpty)
    let operation: Task<Void, Never>?
    switch action {
    case "enable": operation = model.setEnabled(true)
    case "use": operation = model.setCurrentPreset(second)
    case "resume": operation = model.resumeResourceRecovery()
    default:
        model.agentUnavailable = true
        operation = model.retryBackgroundService()
    }
    try #require(operation != nil)
    await operation?.value
    let saved = try #require(try store.loadRules())
    #expect(saved.globalEnabled)
    #expect(saved.alignmentRequest?.resumesResourcePause == (action == "restart" ? nil : true))
    #expect(saved.activePresetID == (action == "use" ? second.id : first.id))
    // The manager only saves intent; the agent owns clearing its checkpoint.
    #expect(try Data(contentsOf: root.appendingPathComponent("runtime.json")) == runtimeBytes)
    #expect(!model.isRunning)
}
