import Darwin
import Foundation
import Testing
@testable import PhontoCore

private let resourceTargets = ["11111111-0000-5000-8000-000000000001", "11111111-0000-5000-8000-000000000002"]

/// Counters and two immutable results keep the diagnostic backend bounded. An
/// unbounded mock invocation log would itself obscure the retention signal.
private actor ResourceStressBackend: WallpaperBackend {
    private let listing: BackendEvent
    private let selections: [String: BackendEvent]
    private(set) var listCount = 0
    private(set) var activationCount = 0
    private(set) var busyCount = 0

    init() throws {
        let items = resourceTargets.map { id in
            #"{"id":"\#(id)","name":"Synthetic resource stress fixture","resource_state":"ready","selection":"not_selected","can_delete":true,"video_path":"/fixture/video.mov","thumbnail_path":"/fixture/thumbnail.png","ownership_changed":false}"#
        }.joined(separator: ",")
        listing = try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"list","backend_state":"ready","catalog_compatibility":{"state":"compatible","local_version":2,"system_version":2,"can_upgrade":false},"capabilities":{"activation_v1":true},"items":[\#(items)]}"#.utf8))
        selections = try Dictionary(uniqueKeysWithValues: resourceTargets.map { id in
            (id, try BackendEvent.decode(Data(#"{"version":1,"type":"result","command":"activate","status":"activated","asset_id":"\#(id)","scope":"all_displays_and_spaces","slots":["desktop","screen_saver"],"changed_nodes":2}"#.utf8)))
        })
    }

    func performRequest(_ arguments: [String], expectedCommand: String,
             progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        if expectedCommand == "list" {
            listCount += 1
            if listCount.isMultiple(of: 97) {
                busyCount += 1
                throw BackendFailure(code: "busy", message: "Synthetic concurrent writer")
            }
            return listing
        }
        guard expectedCommand == "activate", arguments.count > 1, let event = selections[arguments[1]] else {
            throw BackendFailure(code: "invalid_command", message: "Unexpected resource stress command")
        }
        activationCount += 1
        return event
    }
}

@MainActor private final class ResourceStressFixture {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("phonto-resource-stress-\(UUID())")
    let store: AutomationStore
    let control: AutomationControl
    let backend: ResourceStressBackend
    let identity: AutomationAppIdentity
    var instant = ISO8601DateFormatter().date(from: "2024-01-01T20:00:00Z")!
    var appearance: AutomationAppearance = .light
    var locationRequests = 0
    var reschedules = 0

    init() throws {
        store = AutomationStore(directory: root)
        control = AutomationControl(rootURL: root)
        backend = try ResourceStressBackend()
        let executable = AutomationExecutableIdentity(device: 1, inode: 1, sha256: String(repeating: "a", count: 64))
        identity = AutomationAppIdentity(appPath: "/synthetic/Phonto.app", version: "stress", build: "1",
            sourceSHA256: String(repeating: "b", count: 64), device: 1, inode: 1, backend: executable, agent: executable)
        let baseline = instant.addingTimeInterval(-86400)
        let rules = [
            AutomationRule(trigger: .daily(hour: 0, minute: 0), targetID: resourceTargets[0], activatedAt: baseline),
            AutomationRule(trigger: .solarAltitude(degrees: -6, direction: .falling), targetID: resourceTargets[1], activatedAt: baseline),
            AutomationRule(trigger: .appearance(.light), targetID: resourceTargets[0], activatedAt: baseline),
            AutomationRule(trigger: .appearance(.dark), targetID: resourceTargets[1], activatedAt: baseline)
        ]
        _ = try store.saveRules(AutomationDocument(globalEnabled: true, activatedAt: baseline,
            autoUpdateLocation: true, rules: rules), expectedRevision: nil, now: baseline)
        let zone = TimeZone(secondsFromGMT: 0)!
        let location = AutomationLocation(latitude: 0, longitude: 0, timeZoneIdentifier: zone.identifier)
        let fix = AutomationLocationFix(latitude: 0, longitude: 0, timestamp: instant,
            horizontalAccuracy: 100, systemTimeZoneID: zone.identifier)
        _ = try store.saveRuntime(AutomationRuntime(lastCheckedAt: baseline, observedAppearance: .light,
            locationState: AutomationLocationState(status: .ready, fix: fix, lastAttemptAt: instant,
                solarContext: location, solarContextBaseline: baseline)), expectedRevision: nil, now: instant)
    }

    func coordinator() throws -> AutomationExecutionCoordinator {
        let coordinator = try AutomationExecutionCoordinator(storage: store, control: control,
            session: control.publishSession(identity: identity), backend: backend,
            validateInstallation: {}, confirmNoWriters: {}, now: { [self] in instant },
            appearance: { [self] in appearance }, timeZone: { TimeZone(secondsFromGMT: 0)! })
        coordinator.reschedule = { [weak self] _ in self?.reschedules += 1 }
        coordinator.locationRequestHandler = { [weak self, weak coordinator] requested in
            guard requested, let self else { return }
            self.locationRequests += 1
            coordinator?.updateLocation(.fix(AutomationLocationFix(latitude: 0, longitude: 0,
                timestamp: self.instant, horizontalAccuracy: 100,
                systemTimeZoneID: TimeZone(secondsFromGMT: 0)!.identifier)))
        }
        return coordinator
    }

    func dispose() { try? FileManager.default.removeItem(at: root) }
}

private func resourceMemoryBytes() throws -> (resident: UInt64, footprint: UInt64) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    guard result == KERN_SUCCESS else { throw NSError(domain: NSMachErrorDomain, code: Int(result)) }
    return (UInt64(info.resident_size), UInt64(info.phys_footprint))
}

private func resourceReport(_ line: String) {
    FileHandle.standardOutput.write(Data(("PHONTO_RESOURCE_STRESS " + line + "\n").utf8))
}

/// Run explicitly so the normal suite does not repeatedly perform thousands of
/// durable fixture writes. Memory samples are evidence, not a flaky RSS gate.
@Test(.enabled(if: ProcessInfo.processInfo.environment["PHONTO_AUTOMATION_STRESS"] == "1",
               "Set PHONTO_AUTOMATION_STRESS=1 for the isolated resource diagnostic."))
@MainActor func automationCoordinatorResourceStress() async throws {
    let fixture = try ResourceStressFixture(); defer { fixture.dispose() }
    var coordinator: AutomationExecutionCoordinator? = try fixture.coordinator()
    coordinator?.notify(.start); await coordinator?.waitUntilIdle()
    resourceReport("pid=\(getpid()) phase=start")
    // Distinct actual solar executions fill and then exercise the 512-entry
    // identity window, including coalesced location completion and Busy reads.
    for _ in 0..<600 {
        fixture.instant.addTimeInterval(86400)
        coordinator?.notify(.timer); coordinator?.notify(.configuration)
        await coordinator?.waitUntilIdle()
    }
    #expect(coordinator?.checkpoint.consumedSolarIDs.count == 512)
    let warm = try resourceMemoryBytes()
    resourceReport("phase=warmup solar_days=600 resident=\(warm.resident) footprint=\(warm.footprint)")

    var bounded = true
    var releasedCoordinators = 0
    for batch in 1...6 {
        for step in 0..<400 {
            fixture.instant.addTimeInterval(60)
            fixture.appearance = fixture.appearance == .light ? .dark : .light
            // Deliberately duplicate events before yielding. The production
            // coordinator must coalesce these without retaining one task each.
            for _ in 0..<3 {
                coordinator?.notify(.timer); coordinator?.notify(.configuration); coordinator?.notify(.appearance)
            }
            if step.isMultiple(of: 20) { coordinator?.notify(.wake) }
            await coordinator?.waitUntilIdle()
            if let checkpoint = coordinator?.checkpoint {
                bounded = bounded && checkpoint.recentResults.count <= 20 && checkpoint.consumedSolarIDs.count <= 512
                    && checkpoint.pendingOccurrence == nil
            } else { bounded = false }
        }
        weak let previous = coordinator
        coordinator = nil
        if previous == nil { releasedCoordinators += 1 }
        coordinator = try fixture.coordinator()
        coordinator?.notify(.start); await coordinator?.waitUntilIdle()
        try await Task.sleep(for: .milliseconds(20))
        let memory = try resourceMemoryBytes()
        let stateBytes = try Data(contentsOf: fixture.root.appendingPathComponent("runtime.json")).count
        resourceReport("phase=batch batch=\(batch) rounds=\(batch * 400) resident=\(memory.resident) footprint=\(memory.footprint) runtime_bytes=\(stateBytes) recent=\(coordinator?.checkpoint.recentResults.count ?? -1) solar=\(coordinator?.checkpoint.consumedSolarIDs.count ?? -1) released=\(releasedCoordinators)")
    }
    #expect(bounded && releasedCoordinators == 6)
    #expect(coordinator?.checkpoint.recentResults.count == 20)
    #expect(coordinator?.checkpoint.consumedSolarIDs.count == 512)
    #expect(await fixture.backend.activationCount > 2000)
    #expect(await fixture.backend.busyCount > 0)
    #expect(fixture.locationRequests > 600)
    let lists = await fixture.backend.listCount
    let activations = await fixture.backend.activationCount
    let busy = await fixture.backend.busyCount
    weak let finalCoordinator = coordinator
    coordinator = nil
    #expect(finalCoordinator == nil)
    resourceReport("phase=complete pid=\(getpid()) list=\(lists) activate=\(activations) busy=\(busy) location=\(fixture.locationRequests) reschedules=\(fixture.reschedules) released=\(releasedCoordinators + (finalCoordinator == nil ? 1 : 0))")
    if let seconds = Int(ProcessInfo.processInfo.environment["PHONTO_AUTOMATION_STRESS_HOLD_SECONDS"] ?? ""), seconds > 0 {
        resourceReport("phase=hold seconds=\(min(seconds, 60))")
        try await Task.sleep(for: .seconds(min(seconds, 60)))
    }
}
