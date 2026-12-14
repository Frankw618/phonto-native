import Foundation
import Darwin
import Testing
@testable import PhontoCore

@MainActor private final class MaintenanceAdmissionRegistration: AutomationServiceRegistration {
    var status = AutomationServiceStatus.notRegistered
    var registrations = 0
    var onRegister: (() throws -> Void)?
    func register() throws { registrations += 1; try onRegister?(); status = .enabled }
    func unregister() async throws { status = .notRegistered }
}

@MainActor private struct MaintenanceAdmissionFixture {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("phonto-maintenance-admission-\(UUID())")
    var state: URL { root.appendingPathComponent("state") }
    var automation: URL { state.appendingPathComponent("automation") }
    var store: AutomationStore { AutomationStore(directory: automation) }
    var marker: URL { state.appendingPathComponent("maintenance.json") }
    var identity: AutomationAppIdentity {
        let executable = AutomationExecutableIdentity(device: 1, inode: 2, sha256: String(repeating: "a", count: 64))
        return AutomationAppIdentity(appPath: root.appendingPathComponent("Phonto.app").path,
            version: "fixture", build: "1", sourceSHA256: String(repeating: "b", count: 64),
            device: 1, inode: 3, backend: executable, agent: executable)
    }
    init(globalEnabled: Bool = true) throws {
        _ = try store.saveRules(AutomationDocument(globalEnabled: globalEnabled, presets: []), expectedRevision: nil)
    }
    func acceptMaintenance() throws { try Data("{}".utf8).write(to: marker) }
    func dispose() { try? FileManager.default.removeItem(at: root) }
}

@Test @MainActor func automationMaintenanceAcceptedMarkerRejectsNewRulesAndRegistrationSnapshots() async throws {
    let fixture = try MaintenanceAdmissionFixture(globalEnabled: false); defer { fixture.dispose() }
    let saved = try #require(try fixture.store.loadRules())
    let before = try Data(contentsOf: fixture.automation.appendingPathComponent("rules.json"))
    try fixture.acceptMaintenance()
    var enteredRegistration = false
    #expect(throws: BackendFailure.self) {
        try fixture.store.withRulesSnapshot(expected: saved) { enteredRegistration = true }
    }
    var enteredMutation = false
    await #expect(throws: BackendFailure.self) {
        try await fixture.store.withRulesTransaction(expected: saved) { _ in enteredMutation = true }
    }
    #expect(!enteredRegistration && !enteredMutation)
    var changed = saved; changed.globalEnabled = true
    #expect(throws: BackendFailure.self) {
        try fixture.store.saveRules(changed, expectedRevision: saved.revision)
    }
    #expect(try Data(contentsOf: fixture.automation.appendingPathComponent("rules.json")) == before)
    #expect(try fixture.store.loadRules() == saved)
}

@Test @MainActor func automationMaintenanceAcceptedDuringEnablePreflightCannotRegister() async throws {
    let fixture = try MaintenanceAdmissionFixture(); defer { fixture.dispose() }
    let registration = MaintenanceAdmissionRegistration()
    var inspections = 0
    let service = AutomationService(rootURL: fixture.automation, registration: registration,
        inspectIdentity: { fixture.identity }, confirmNoWriters: {
            inspections += 1
            // A second manager's already-reviewed uninstall publishes its
            // acceptance after this manager's initial read-only preflight.
            try fixture.acceptMaintenance()
        }, confirmNoLocationSetup: {}, requestStart: {}, inspectProcess: { _ in nil }, isReady: { _, _ in true })
    await #expect(throws: BackendFailure.self) { try await service.enable() }
    #expect(inspections == 1 && registration.registrations == 0)
    #expect(registration.status == .notRegistered)
    #expect(!FileManager.default.fileExists(atPath: fixture.automation.appendingPathComponent("service-state.json").path))
}

@Test @MainActor func automationMaintenanceAcceptedBeforeFirstRulesSaveCreatesNoAutomationState() throws {
    let fixture = try MaintenanceAdmissionFixture(); defer { fixture.dispose() }
    try FileManager.default.removeItem(at: fixture.automation)
    try fixture.acceptMaintenance()
    #expect(throws: BackendFailure.self) {
        try fixture.store.saveRules(AutomationDocument(globalEnabled: true, presets: []), expectedRevision: nil)
    }
    #expect(throws: BackendFailure.self) {
        try fixture.store.withRulesSnapshot(expected: nil) { Issue.record("Maintenance cannot admit registration") }
    }
    #expect(!FileManager.default.fileExists(atPath: fixture.automation.path))
}

@Test @MainActor func automationRegistrationHoldsTheLeaseThatExcludesMaintenanceAcceptance() async throws {
    let fixture = try MaintenanceAdmissionFixture(); defer { fixture.dispose() }
    let registration = MaintenanceAdmissionRegistration()
    let before = try #require(try fixture.store.loadRules())
    var checked = false
    registration.onRegister = {
        // A separate descriptor has the same kernel lock exclusion as the
        // other process's Rust maintenance admission.
        let descriptor = open(fixture.automation.appendingPathComponent("rules.lock").path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        #expect(flock(descriptor, LOCK_EX | LOCK_NB) != 0)
        let otherManager = AutomationStore(directory: fixture.automation)
        var changed = before; changed.globalEnabled = false
        #expect(throws: AutomationStoreError.self) { try otherManager.saveRules(changed, expectedRevision: before.revision) }
        checked = true
    }
    let service = AutomationService(rootURL: fixture.automation, registration: registration,
        inspectIdentity: { fixture.identity }, confirmNoWriters: {}, confirmNoLocationSetup: {},
        requestStart: {}, inspectProcess: { _ in nil }, isReady: { _, _ in true })
    try await service.enable()
    #expect(checked && registration.registrations == 1 && registration.status == .enabled)
    #expect(try fixture.store.loadRules() == before)
    #expect(!FileManager.default.fileExists(atPath: fixture.marker.path))
}

@Test(arguments: [AutomationManualPurpose.libraryMutation, .locationAuthorization])
@MainActor func automationMaintenanceAcceptedRejectsManualPublicationWithoutCreatingFreshState(_ purpose: AutomationManualPurpose) async throws {
    for fresh in [false, true] {
        let fixture = try MaintenanceAdmissionFixture(globalEnabled: false); defer { fixture.dispose() }
        if fresh { try FileManager.default.removeItem(at: fixture.automation) }
        try fixture.acceptMaintenance()
        let gate = AutomationManualSelectionGate(rootURL: fixture.automation, confirmNoWriters: {})
        defer { gate.abandon() }
        await #expect(throws: BackendFailure.self) { try await gate.begin(purpose: purpose) }
        #expect(!FileManager.default.fileExists(atPath: fixture.automation.appendingPathComponent("manual.lock").path))
        #expect(try gate.control.manualRequest() == nil)
        if fresh { #expect(!FileManager.default.fileExists(atPath: fixture.automation.path)) }
    }
}

/// A native child holds the real kernel lease and publishes the marker on a
/// pipe command. It models a separate Rust maintenance process without HOME
/// overrides, live services, or timing-dependent sleeps.
private final class MaintenanceAdmissionProcess {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var stopped = false

    init(root: URL, rulesLock: URL, marker: URL) throws {
        let source = root.appendingPathComponent("admission-helper.c")
        let executable = root.appendingPathComponent("admission-helper")
        try Data(#"""
        #include <fcntl.h>
        #include <sys/file.h>
        #include <unistd.h>
        int main(int argc, char **argv) {
            if (argc != 3) return 2;
            int lease = open(argv[1], O_RDWR | O_CLOEXEC | O_NOFOLLOW);
            if (lease < 0 || flock(lease, LOCK_EX | LOCK_NB) != 0) return 3;
            if (write(1, "r", 1) != 1) return 4;
            char command;
            while (read(0, &command, 1) == 1) {
                if (command == 'q') break;
                if (command != 'm') return 5;
                int marker = open(argv[2], O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
                if (marker < 0 || write(marker, "{}", 2) != 2 || fsync(marker) != 0) return 6;
                close(marker);
                if (write(1, "m", 1) != 1) return 7;
            }
            flock(lease, LOCK_UN); close(lease);
            return 0;
        }
        """#.utf8).write(to: source)
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compiler.arguments = ["clang", "-x", "c", source.path, "-o", executable.path]
        compiler.standardInput = FileHandle.nullDevice
        compiler.standardOutput = FileHandle.nullDevice
        compiler.standardError = FileHandle.nullDevice
        try compiler.run(); compiler.waitUntilExit()
        guard compiler.terminationStatus == 0 else { throw AutomationStoreError.io("Cannot build the native admission fixture") }
        process.executableURL = executable
        process.arguments = [rulesLock.path, marker.path]
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        do { try readReply("r") }
        catch { stop(); throw error }
    }

    func publishMarker() throws {
        try input.fileHandleForWriting.write(contentsOf: Data("m".utf8))
        try readReply("m")
    }

    private func readReply(_ expected: String) throws {
        var pollState = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
        guard poll(&pollState, 1, 5_000) > 0,
              try output.fileHandleForReading.read(upToCount: 1) == Data(expected.utf8) else {
            throw AutomationStoreError.io("The admission fixture did not reach its checkpoint")
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        try? input.fileHandleForWriting.close()
        process.waitUntilExit()
    }
    deinit { stop() }
}

@Test(.timeLimit(.minutes(1))) @MainActor func automationMaintenanceChildProcessExcludesManualAdmissionAcrossPublication() async throws {
    let fixture = try MaintenanceAdmissionFixture(globalEnabled: false); defer { fixture.dispose() }
    let child = try MaintenanceAdmissionProcess(root: fixture.root,
        rulesLock: fixture.automation.appendingPathComponent("rules.lock"), marker: fixture.marker)
    defer { child.stop() }
    let gate = AutomationManualSelectionGate(rootURL: fixture.automation, confirmNoWriters: {})
    defer { gate.abandon() }
    await #expect(throws: (any Error).self) { try await gate.begin(purpose: .libraryMutation) }
    #expect(try gate.control.manualRequest() == nil)
    #expect(!FileManager.default.fileExists(atPath: fixture.automation.appendingPathComponent("manual.lock").path))
    gate.abandon()
    try child.publishMarker()
    child.stop()
    await #expect(throws: BackendFailure.self) { try await gate.begin(purpose: .libraryMutation) }
    #expect(try gate.control.manualRequest() == nil)
}

@Test(.timeLimit(.minutes(1))) @MainActor func automationMaintenanceManualAdmissionReleasesRulesBeforeAwaitingDrain() async throws {
    let fixture = try MaintenanceAdmissionFixture(); defer { fixture.dispose() }
    let gate = AutomationManualSelectionGate(rootURL: fixture.automation,
        confirmNoWriters: { Issue.record("The fixture agent must acknowledge its manual barrier") })
    let session = try gate.control.publishSession(identity: fixture.identity)
    let begin = Task { @MainActor in try await gate.begin(purpose: .libraryMutation, timeout: .seconds(5)) }
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while try gate.control.manualRequest() == nil {
        guard ContinuousClock.now < deadline else { throw AutomationStoreError.io("Manual request was not published") }
        await Task.yield()
    }
    let request = try #require(try gate.control.manualRequest())
    let rules = open(fixture.automation.appendingPathComponent("rules.lock").path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
    try #require(rules >= 0)
    defer { close(rules) }
    #expect(flock(rules, LOCK_EX | LOCK_NB) == 0)
    _ = flock(rules, LOCK_UN)
    let manual = open(fixture.automation.appendingPathComponent("manual.lock").path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
    try #require(manual >= 0)
    defer { close(manual) }
    #expect(flock(manual, LOCK_EX | LOCK_NB) != 0)
    try gate.control.acknowledgeManual(request, session: session)
    let admitted = try await begin.value
    try fixture.acceptMaintenance()
    // Completion is drainage, not admission: a retained marker must not trap
    // an already-started writer behind a lease that can never be released.
    try gate.complete(admitted)
    #expect(try gate.control.manualCompletion(for: request) != nil)
    #expect(flock(manual, LOCK_EX | LOCK_NB) == 0)
    _ = flock(manual, LOCK_UN)
}

@Test @MainActor func automationMaintenanceMarkerStillAllowsExplicitStopAndDrain() async throws {
    let fixture = try MaintenanceAdmissionFixture(); defer { fixture.dispose() }
    try fixture.acceptMaintenance()
    let registration = MaintenanceAdmissionRegistration()
    registration.status = .enabled
    let service = AutomationService(rootURL: fixture.automation, registration: registration,
        inspectIdentity: { fixture.identity }, confirmNoWriters: {}, confirmNoLocationSetup: {}, inspectProcess: { _ in nil })
    try await service.stopAndUnregister(timeout: .seconds(1))
    #expect(registration.status == .notRegistered && registration.registrations == 0)
    #expect(try service.control.stopRequest() != nil)
    #expect(FileManager.default.fileExists(atPath: fixture.marker.path))
}
