import Foundation

private func expectDiskImageFailure(_ scenario: String, _ body: () throws -> Void) throws {
    do { try body() }
    catch let error as DiskImageCleanupFailure { throw error }
    catch { return }
    throw ToolFailure("Disk-image fixture accepted \(scenario)")
}

private func rawFixtureImage(_ payload: URL, output: URL) throws {
    try run("/usr/sbin/diskutil", ["image", "create", "from", "--format", "UDZO", "--volumeName", "Phonto Test", payload.path, output.path])
}

private func workspaceCleanupFixtures(app: URL, manifest: URL, image: URL, root: URL) throws {
    for operationFails in [false, true] {
        var retained: DiskImageCleanupFailure?
        var removalWorkspace: URL?
        do {
            try withDiskImageWorkspace(remove: { workspace in
                removalWorkspace = workspace
                throw ToolFailure("Injected workspace removal failure")
            }) { workspace in
                try Data("fixture".utf8).write(to: workspace.appendingPathComponent("sentinel"))
                if operationFails { throw ToolFailure("Injected prior operation failure") }
            }
        } catch let error as DiskImageCleanupFailure {
            guard error.workspace == removalWorkspace, error.device == nil else { throw error }
            retained = error
        }
        guard let retained else { throw ToolFailure("Workspace removal failure was reported as success") }
        let sentinelSurvived = exists(retained.workspace.appendingPathComponent("sentinel"))
        try require(sentinelSurvived && retained.description.contains("Injected workspace removal failure"), "Workspace cleanup failure lost its path or error")
        if operationFails { try require(retained.description.contains("Injected prior operation failure"), "Cleanup masked the prior failure") }
        try fm.removeItem(at: retained.workspace)
    }

    var verificationFailure: DiskImageCleanupFailure?
    var verificationWorkspace: URL?
    do {
        try withMountedDiskImage(image, removeWorkspace: { workspace in
            verificationWorkspace = workspace
            throw ToolFailure("Injected verification workspace removal failure")
        }) { mount in
            _ = try validateApp(validateDiskImageContents(mount), detachedManifest: manifest)
        }
    } catch let error as DiskImageCleanupFailure {
        guard error.workspace == verificationWorkspace, error.device == nil,
              !error.description.contains("Operation also failed:"),
              !exists(error.workspace.appendingPathComponent("mounted")) else { throw error }
        verificationFailure = error
    }
    guard let verificationFailure else { throw ToolFailure("Verification workspace cleanup failure was reported as success") }
    try fm.removeItem(at: verificationFailure.workspace)

    let output = root.appendingPathComponent("cleanup-must-prevent-publication.dmg")
    var creationFailure: DiskImageCleanupFailure?
    var creationWorkspace: URL?
    do {
        try createDiskImage(app: app, manifest: manifest, output: output,
                            removeWorkspace: { workspace in
                                creationWorkspace = workspace
                                throw ToolFailure("Injected creation workspace removal failure")
                            })
    } catch let error as DiskImageCleanupFailure {
        // An unexpected nested attach/eject failure owns a different retained
        // workspace. Preserve it and its diagnostics instead of test teardown.
        guard error.workspace == creationWorkspace, error.device == nil,
              !error.description.contains("Operation also failed:") else { throw error }
        creationFailure = error
    }
    guard let creationFailure else { throw ToolFailure("Creation workspace cleanup failure was reported as success") }
    try require(!exists(output), "Workspace cleanup failure published the final image")
    try require(try fm.contentsOfDirectory(atPath: root.path).allSatisfy { !$0.hasPrefix(".Phonto-image-") }, "Failed creation left an unreported prepared image")
    try fm.removeItem(at: creationFailure.workspace)
}

func diskImageSelfTest(_ app: URL) throws {
    try validateApp(app)
    let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("phonto-dmg-test-\(UUID().uuidString)")
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let copied = root.appendingPathComponent("Phonto.app")
    try copyApp(app, copied)
    try require(!exists(appManifestURL(copied)), "Fixture unexpectedly has an adjacent manifest")
    let manifest = appManifestURL(app)
    try validateApp(copied, detachedManifest: manifest)
    try expectDiskImageFailure("missing adjacent manifest") { try validateApp(copied) }
    try expectDiskImageFailure("legacy validation with an explicit manifest") {
        try validateApp(copied, allowLegacy: true, detachedManifest: manifest)
    }

    let response: [String: Any] = ["system-entities": [
        ["dev-entry": "disk42", "content-hint": "GUID_partition_scheme"],
        ["dev-entry": "disk43", "content-hint": "Apple_APFS_Container"],
        ["dev-entry": "disk43s1", "mount-point": "/private/tmp/fixture-volume"]
    ]]
    try require(try diskImageDevice(response, existing: []) == "/dev/disk42", "Fixture chose a synthesized container instead of the attached whole disk")
    try expectDiskImageFailure("an existing device") { _ = try diskImageDevice(response, existing: ["/dev/disk42"]) }
    for invalid in ["disk42s1", "disk42 extra", "/dev/disk42/other"] {
        try expectDiskImageFailure("an invalid device identifier") {
            _ = try diskImageDevice(["system-entities": [["dev-entry": invalid]]], existing: [])
        }
    }

    let image = root.appendingPathComponent("valid.dmg")
    try createDiskImage(app: copied, manifest: manifest, output: image)
    let originalImage = try fileRecord(image)
    try expectDiskImageFailure("overwriting an existing image") { try createDiskImage(app: copied, manifest: manifest, output: image) }
    try require(try jsonData(fileRecord(image)) == jsonData(originalImage), "Refused creation changed the previous image")

    var firstMount: URL?
    try withMountedDiskImage(image) { mount in
        firstMount = mount
        let mountedApp = try validateDiskImageContents(mount)
        try require(!exists(appManifestURL(mountedApp)), "Consumer image contains an adjacent manifest")
        let installedCopy = root.appendingPathComponent("Copied from DMG/Phonto.app")
        try fm.createDirectory(at: installedCopy.deletingLastPathComponent(), withIntermediateDirectories: false)
        try copyApp(mountedApp, installedCopy)
        try validateApp(installedCopy, detachedManifest: manifest)
        try require(try treeHash(installedCopy) == treeHash(app), "App copied from the image differs from the source")
        // Verifying the same image must not reuse or eject this existing mount.
        try verifyDiskImage(image, manifest: manifest)
        try require(exists(mountedApp), "Nested verification removed a pre-existing mount")
    }
    try require(firstMount != nil && !exists(firstMount!), "Successful verification left its mount behind")
    try workspaceCleanupFixtures(app: app, manifest: manifest, image: image, root: root)

    var damaged = try readJSON(manifest)
    damaged["app_sha256"] = String(repeating: "0", count: 64)
    let damagedManifest = root.appendingPathComponent("damaged-manifest.json")
    try writeJSON(damaged, damagedManifest)
    var rejectedMount: URL?
    try expectDiskImageFailure("a damaged external manifest") {
        try withMountedDiskImage(image) { mount in
            rejectedMount = mount
            try validateApp(validateDiskImageContents(mount), detachedManifest: damagedManifest)
        }
    }
    try require(rejectedMount != nil && !exists(rejectedMount!), "Rejected verification left its mount behind")
    try expectDiskImageFailure("an absent external manifest") {
        try verifyDiskImage(image, manifest: root.appendingPathComponent("missing.json"))
    }

    let payload = root.appendingPathComponent("bad-layout")
    try fm.createDirectory(at: payload, withIntermediateDirectories: false)
    try copyApp(app, payload.appendingPathComponent("Phonto.app"))
    let shortcut = payload.appendingPathComponent("Applications")
    try fm.createSymbolicLink(atPath: shortcut.path, withDestinationPath: "/Applications")
    let extra = payload.appendingPathComponent("Phonto.app.manifest.json")
    try Data("{}".utf8).write(to: extra)
    let extraImage = root.appendingPathComponent("extra-json.dmg")
    try rawFixtureImage(payload, output: extraImage)
    try expectDiskImageFailure("a visible maintenance JSON in the image") { try verifyDiskImage(extraImage, manifest: manifest) }
    try fm.removeItem(at: extra)
    try fm.removeItem(at: shortcut)
    try fm.createSymbolicLink(atPath: shortcut.path, withDestinationPath: root.path)
    let wrongLinkImage = root.appendingPathComponent("wrong-link.dmg")
    try rawFixtureImage(payload, output: wrongLinkImage)
    try expectDiskImageFailure("an Applications shortcut pointing elsewhere") { try verifyDiskImage(wrongLinkImage, manifest: manifest) }
    try fm.removeItem(at: shortcut)
    try fm.createSymbolicLink(atPath: shortcut.path, withDestinationPath: "/Applications")
    let hidden = payload.appendingPathComponent(".developer-manifest.json")
    try Data("{}".utf8).write(to: hidden)
    try expectDiskImageFailure("a hidden maintenance file") { _ = try validateDiskImageContents(payload) }
    try fm.removeItem(at: hidden)

    let helper = copied.appendingPathComponent("Contents/Helpers/phonto")
    let permissions = try fm.attributesOfItem(atPath: helper.path)[.posixPermissions]!
    try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: helper.path)
    let invalidOutput = root.appendingPathComponent("invalid-output.dmg")
    try expectDiskImageFailure("non-executable app code") { try createDiskImage(app: copied, manifest: manifest, output: invalidOutput) }
    try require(!exists(invalidOutput), "Invalid app published an image")
    try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: helper.path)

    // A payload probe must never execute before the signature/hash rejection.
    let probe = copied.appendingPathComponent("Contents/Helpers/PhontoUninstaller.app/Contents/MacOS/PhontoUninstaller")
    try Data("#!/bin/sh\n/usr/bin/touch \"$0.probe-was-run\"\nprintf '%s\\n' 'PhontoUninstaller protocol 1'\n".utf8).write(to: probe)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: probe.path)
    try expectDiskImageFailure("a replaced executable probe") { try validateApp(copied, detachedManifest: manifest) }
    try require(!exists(URL(fileURLWithPath: probe.path + ".probe-was-run")), "Rejected app executed its replaced probe")

    var retained: DiskImageCleanupFailure?
    do {
        try withMountedDiskImage(image, eject: { _ in throw ToolFailure("Injected eject failure") }) { _ in
            throw ToolFailure("Injected verification failure")
        }
    } catch let failure as DiskImageCleanupFailure {
        retained = failure
    }
    guard let retained, let device = retained.device else { throw ToolFailure("Failed ejection did not retain its device and workspace") }
    let retainedChecks: Result<Void, Error>
    do {
        try require(exists(retained.workspace.appendingPathComponent("verified.dmg")), "Failed ejection lost its backing image")
        try require(exists(retained.workspace.appendingPathComponent("mounted/Phonto.app")), "Failed ejection lost its mount")
        try require(retained.description.contains("Injected verification failure") && retained.description.contains("Injected eject failure"),
                    "Failed ejection hid the validation failure")
        retainedChecks = .success(())
    } catch { retainedChecks = .failure(error) }
    try ejectDiskImage(device)
    try fm.removeItem(at: retained.workspace)
    try retainedChecks.get()
    print("DMG fixtures passed: external manifests, native image/copy verification, existing-image isolation, device ownership, extra files, shortcut, permissions, probe ordering, and failure/ejection/workspace cleanup")
}
