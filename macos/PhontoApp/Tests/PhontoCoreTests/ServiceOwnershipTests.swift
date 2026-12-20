import Foundation
import Testing
@testable import PhontoCore

@Test func onlyInstalledManagerOwnsTheBackgroundLabels() {
    let installed = "/Applications/Phonto.app"
    let manager = "/Contents/MacOS/PhontoManager"
    let identifier = "local.frank.phonto.manager"
    #expect(AutomationInstallation.ownsServices(appPath: installed, bundleID: identifier, executablePath: installed + manager))
    for copy in ["/tmp/Phonto.app", "/project/dist/Phonto.app", "/Volumes/Phonto/Phonto.app",
                 "/Applications/previous.app", "/Applications/Phonto.app.backup/Phonto.app"] {
        #expect(!AutomationInstallation.ownsServices(appPath: copy, bundleID: identifier, executablePath: copy + manager))
        #expect(!AutomationInstallation.ownsServices(appPath: installed, bundleID: identifier, executablePath: copy + manager))
        #expect(!AutomationInstallation.ownsServices(appPath: copy, bundleID: identifier, executablePath: installed + manager))
    }
    #expect(!AutomationInstallation.ownsServices(appPath: installed, bundleID: identifier + ".development", executablePath: installed + manager))
    #expect(!AutomationInstallation.ownsServices(appPath: installed, bundleID: identifier, executablePath: nil))
}

@Test @MainActor func testHostCannotInspectOrControlProductionServices() async throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    // Supplying an installed URL never turns a test process into its owner.
    let app = URL(fileURLWithPath: AutomationInstallation.installedPath)
    let service = AutomationService(rootURL: root, appURL: app)
    let probe = AutomationLocationProbeService(appURL: app, rootURL: root)
    #expect(service.status == .unknown)
    #expect(probe.status == .unknown)
    await #expect(throws: (any Error).self) { try await service.enable() }
    await #expect(throws: (any Error).self) { try await service.stopAndUnregister(timeout: .zero) }
    await #expect(throws: (any Error).self) { try await probe.unregisterAndClean(timeout: .zero) }
    #expect(!FileManager.default.fileExists(atPath: root.path))
}
