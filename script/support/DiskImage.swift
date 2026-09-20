import Foundation

/// The retained workspace contains a private image copy, never the caller's
/// original image. Do not delete it while attachment ownership is unresolved.
struct DiskImageCleanupFailure: Error, CustomStringConvertible {
    let description: String
    let device: String?
    let workspace: URL
}

private func diskImageWorkspace() throws -> URL {
    let root = fm.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("phonto-dmg-\(UUID().uuidString)")
    try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return root
}

func removeDiskImageWorkspace(_ workspace: URL) throws {
    try fm.removeItem(at: workspace)
}

/// Cleanup is part of the result. Preserve an unresolved attachment's workspace
/// and report both failures when removing an ordinary workspace also fails.
func withDiskImageWorkspace<T>(remove: (URL) throws -> Void = removeDiskImageWorkspace,
                               _ body: (URL) throws -> T) throws -> T {
    let workspace = try diskImageWorkspace()
    let outcome: Result<T, Error>
    do { outcome = .success(try body(workspace)) }
    catch let error as DiskImageCleanupFailure where error.workspace == workspace { throw error }
    catch { outcome = .failure(error) }
    do { try remove(workspace) }
    catch {
        let operation = if case .failure(let failure) = outcome { " Operation also failed: \(failure)." } else { "" }
        throw DiskImageCleanupFailure(description: "Could not remove temporary disk-image workspace \(workspace.path): \(error).\(operation)",
                                      device: nil, workspace: workspace)
    }
    return try outcome.get()
}

private func diskImagePlist(_ data: Data) throws -> [String: Any] {
    guard let value = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
        throw ToolFailure("Invalid disk-image tool response")
    }
    return value
}

private func existingDiskIdentifiers() throws -> Set<String> {
    let output = try run("/usr/sbin/diskutil", ["list", "-plist"])
    guard let identifiers = try diskImagePlist(Data(output.utf8))["AllDisks"] as? [String] else {
        throw ToolFailure("Cannot inspect existing disk identifiers before attaching an image")
    }
    return Set(identifiers.map { "/dev/" + $0 })
}

/// Resolve the newly returned whole disk, never a partition or an existing
/// device. Synthesized APFS containers later in the response are not ejected.
func diskImageDevice(_ response: [String: Any], existing: Set<String>) throws -> String {
    guard let entries = response["system-entities"] as? [[String: Any]],
          let raw = entries.first?["dev-entry"] as? String else {
        throw ToolFailure("Disk-image attachment did not return its whole disk")
    }
    let device = raw.hasPrefix("/dev/") ? raw : "/dev/" + raw
    try require(device.range(of: #"^/dev/disk[0-9]+$"#, options: .regularExpression) != nil,
                "Disk-image attachment returned an invalid whole disk")
    try require(!existing.contains(device), "Disk-image attachment reused an existing disk; refusing to eject it")
    return device
}

func validateDiskImageMount(_ response: [String: Any], at mount: URL) throws {
    guard let entries = response["system-entities"] as? [[String: Any]] else {
        throw ToolFailure("Disk-image attachment did not return its mounted volume")
    }
    let mounted = entries.compactMap { $0["mount-point"] as? String }
    try require(mounted.count == 1 && URL(fileURLWithPath: mounted[0]).standardizedFileURL == mount.standardizedFileURL,
                "Disk image did not mount only at its requested private location")
    try require(try mount.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly == true,
                "Disk-image verification requires a read-only volume")
}

/// Preserve stdout even on an attachment failure: a returned device can still
/// require cleanup. A launch failure throws before an attachment was attempted.
private func attachDiskImage(_ image: URL, mount: URL) throws -> (status: Int32, output: Data) {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
    process.arguments = ["image", "attach", "--readOnly", "--nobrowse", "--plist", "--mountPoint", mount.path, image.path]
    process.standardOutput = pipe
    process.standardError = FileHandle.standardError
    process.standardInput = FileHandle.nullDevice
    try process.run()
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, output)
}

func ejectDiskImage(_ device: String) throws {
    try run("/usr/sbin/diskutil", ["eject", device])
}

/// The injectable eject operation is internal to maintenance-tool fixtures.
/// Every normal path, including a rejected payload, releases its own mount.
func withMountedDiskImage<T>(_ image: URL, eject: (String) throws -> Void = ejectDiskImage,
                             removeWorkspace: (URL) throws -> Void = removeDiskImageWorkspace,
                             _ body: (URL) throws -> T) throws -> T {
    let attributes = try fm.attributesOfItem(atPath: image.path)
    try require(attributes[.type] as? FileAttributeType == .typeRegular, "Expected a regular disk-image file")
    return try withDiskImageWorkspace(remove: removeWorkspace) { workspace in
        try inspectMountedDiskImage(image, workspace: workspace, eject: eject, body)
    }
}

private func inspectMountedDiskImage<T>(_ image: URL, workspace: URL, eject: (String) throws -> Void,
                                        _ body: (URL) throws -> T) throws -> T {
    // A private copy prevents reusing an image already mounted by the user and
    // keeps the bytes stable throughout verification.
    let snapshot = workspace.appendingPathComponent("verified.dmg")
    try fm.copyItem(at: image, to: snapshot)
    try run("/usr/bin/hdiutil", ["verify", snapshot.path])
    let existing = try existingDiskIdentifiers()
    let mount = workspace.appendingPathComponent("mounted")
    var attachmentAttempted = false
    var device: String?
    let outcome: Result<T, Error>
    do {
        let attached = try attachDiskImage(snapshot, mount: mount)
        attachmentAttempted = true
        let response = try diskImagePlist(attached.output)
        device = try diskImageDevice(response, existing: existing)
        try require(attached.status == 0, "Disk-image attachment exited with \(attached.status)")
        try validateDiskImageMount(response, at: mount)
        outcome = .success(try body(mount))
    } catch {
        outcome = .failure(error)
    }
    if let device {
        do { try eject(device) }
        catch {
            let verification = if case .failure(let failure) = outcome { " Verification also failed: \(failure)." } else { "" }
            throw DiskImageCleanupFailure(description: "Could not eject \(device): \(error). Retained image and mount at \(workspace.path).\(verification)",
                                          device: device, workspace: workspace)
        }
    } else if attachmentAttempted {
        let reason = if case .failure(let failure) = outcome { String(describing: failure) } else { "Missing device identity" }
        throw DiskImageCleanupFailure(description: "Cannot safely clean up disk-image attachment: \(reason). Retained \(workspace.path); no existing or unidentified disk was ejected.",
                                      device: nil, workspace: workspace)
    }
    return try outcome.get()
}

/// Only filesystem-owned metadata may accompany the two consumer-visible items.
func validateDiskImageContents(_ mount: URL) throws -> URL {
    let entries = try fm.contentsOfDirectory(at: mount, includingPropertiesForKeys: nil)
    let metadata: Set<String> = [".fseventsd", ".Spotlight-V100", ".Trashes", ".DocumentRevisions-V100"]
    var visible = Set<String>()
    for entry in entries {
        let type = try fm.attributesOfItem(atPath: entry.path)[.type] as? FileAttributeType
        if metadata.contains(entry.lastPathComponent) {
            try require(type == .typeDirectory, "Unexpected disk-image filesystem metadata")
        } else {
            visible.insert(entry.lastPathComponent)
        }
    }
    try require(visible == ["Phonto.app", "Applications"], "Disk image must contain only Phonto.app and the Applications shortcut")
    let app = mount.appendingPathComponent("Phonto.app")
    let applications = mount.appendingPathComponent("Applications")
    try require(try fm.attributesOfItem(atPath: app.path)[.type] as? FileAttributeType == .typeDirectory,
                "Disk-image application must be a regular directory")
    try require(try fm.attributesOfItem(atPath: applications.path)[.type] as? FileAttributeType == .typeSymbolicLink,
                "Disk image must have an Applications shortcut")
    try require(try fm.destinationOfSymbolicLink(atPath: applications.path) == "/Applications",
                "Disk-image shortcut must point to /Applications")
    return app
}

func verifyDiskImage(_ image: URL, manifest: URL, sourceRoot: URL? = nil) throws {
    try withMountedDiskImage(image) { mount in
        let app = try validateDiskImageContents(mount)
        let info = try validateApp(app, sourceRoot: sourceRoot, detachedManifest: manifest)
        if info["CFBundleLocalizations"] != nil { try validateAppLanguages(app) }
    }
}

func createDiskImage(app: URL, manifest: URL, output: URL,
                     removeWorkspace: (URL) throws -> Void = removeDiskImageWorkspace) throws {
    try require(output.pathExtension == "dmg", "Disk-image output must end in .dmg")
    try require((try? fm.attributesOfItem(atPath: output.path)) == nil, "Disk-image output already exists")
    try validateApp(app, detachedManifest: manifest)
    let parent = output.deletingLastPathComponent()
    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
    let prepared = parent.appendingPathComponent(".Phonto-image-\(UUID().uuidString).dmg")
    do {
        try withDiskImageWorkspace(remove: removeWorkspace) { workspace in
            let payload = workspace.appendingPathComponent("payload")
            try fm.createDirectory(at: payload, withIntermediateDirectories: false)
            try run("/usr/bin/ditto", ["--norsrc", "--noextattr", app.path, payload.appendingPathComponent("Phonto.app").path])
            try fm.createSymbolicLink(atPath: payload.appendingPathComponent("Applications").path, withDestinationPath: "/Applications")
            let staged = workspace.appendingPathComponent("Phonto.dmg")
            try run("/usr/sbin/diskutil", ["image", "create", "from", "--format", "UDZO", "--volumeName", "Phonto Native", payload.path, staged.path])
            try verifyDiskImage(staged, manifest: manifest)
            try fm.moveItem(at: staged, to: prepared)
        }
        // Publish only after verification and required workspace cleanup finish.
        try fm.moveItem(at: prepared, to: output)
    } catch {
        let failure = error
        if exists(prepared) {
            do { try fm.removeItem(at: prepared) }
            catch { throw ToolFailure("Disk-image creation failed: \(failure). Could not remove prepared image \(prepared.path): \(error)") }
        }
        throw failure
    }
}
