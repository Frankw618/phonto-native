import Foundation

let buildManifestPath = "Contents/Resources/BuildManifest.json"

func appManifestURL(_ app: URL) -> URL { URL(fileURLWithPath: app.path + ".manifest.json") }

func createBuildManifest(root: URL, app: URL, configuration: String, expectedSourceHash: String) throws {
    let source = try sourceManifest(root)
    try require(try string(source, "source_sha256") == expectedSourceHash, "Source changed while compiling; rebuild before delivery")
    let info = try plist(app.appendingPathComponent("Contents/Info.plist"))
    let manifest: [String: Any] = [
        "format_version": 1,
        "app_version": try string(info, "CFBundleShortVersionString"),
        "app_build": try string(info, "CFBundleVersion"),
        "bundle_identifier": try string(info, "CFBundleIdentifier"),
        "minimum_macos": try string(info, "LSMinimumSystemVersion"),
        "configuration": configuration,
        "built_at_utc": ISO8601DateFormatter().string(from: Date()),
        "protocol_version": 1,
        "source_sha256": try string(source, "source_sha256"),
        "git": source["git"] ?? [:],
        "sdk_version": try run("/usr/bin/xcrun", ["--sdk", "macosx", "--show-sdk-version"]),
        "xcode": try run("/usr/bin/xcodebuild", ["-version"]),
        "swift": try run("/usr/bin/xcrun", ["swift", "--version"]),
        "rust": try run("/usr/bin/env", ["rustc", "--version"]),
        "cargo": try run("/usr/bin/env", ["cargo", "--version"]),
        "macos": try run("/usr/bin/sw_vers", ["-productVersion"]),
        "core_version": try run(app.appendingPathComponent("Contents/Helpers/phonto").path, ["--version"]),
        "signing": "ad-hoc local build; not Developer ID signed or notarized"
    ]
    try writeJSON(manifest, app.appendingPathComponent(buildManifestPath))
}

// Full file checksums are detached and created after signing. Embedding the GUI
// executable's final signature hash inside its own signed bundle would be circular.
func sealAppManifest(_ app: URL) throws {
    try validateApp(app, allowLegacy: true)
    let provenance = try readJSON(app.appendingPathComponent(buildManifestPath))
    let records = try treeRecords(app)
    try writeJSON([
        "format_version": 1,
        "bundle_identifier": bundleID,
        "source_sha256": try string(provenance, "source_sha256"),
        "app_sha256": sha(try jsonData(records)),
        "build": provenance,
        "files": records
    ], appManifestURL(app))
}

@discardableResult
func validateApp(_ app: URL, allowLegacy: Bool = false, sourceRoot: URL? = nil, detachedManifest: URL? = nil) throws -> [String: Any] {
    try require(!allowLegacy || detachedManifest == nil, "An explicit manifest requires strict bundle validation")
    let attributes = try fm.attributesOfItem(atPath: app.path)
    try require(attributes[.type] as? FileAttributeType == .typeDirectory, "Expected a regular .app directory")
    let info = try plist(app.appendingPathComponent("Contents/Info.plist"))
    try require(info["CFBundleIdentifier"] as? String == bundleID, "Refusing a bundle with another identifier")
    try require(info["CFBundleExecutable"] as? String == "PhontoManager", "Unexpected GUI executable")
    for path in ["Contents/MacOS/PhontoManager", "Contents/Helpers/phonto"] {
        try require(fm.isExecutableFile(atPath: app.appendingPathComponent(path).path), "Missing executable: \(path)")
    }
    if !allowLegacy {
        let uninstaller = app.appendingPathComponent("Contents/Helpers/PhontoUninstaller.app/Contents/MacOS/PhontoUninstaller")
        try require(fm.isExecutableFile(atPath: uninstaller.path), "Missing uninstall helper")
    }
    try require(exists(app.appendingPathComponent("Contents/Resources/Assets.car")), "Missing layered icon")
    if !allowLegacy, info["CFBundleDisplayName"] as? String == "Phonto Native" {
        for name in ["LICENSE", "NOTICE", "THIRD_PARTY_NOTICES.md", "licenses/inventory.json"] {
            try require(exists(app.appendingPathComponent("Contents/Resources/" + name)), "Missing legal resource: \(name)")
        }
    }
    try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
    // Old installed bundles remain valid rollback inputs. Newly localized
    // candidates must carry both their main-bundle and package resources.
    if info["CFBundleLocalizations"] != nil {
        try require(info["CFBundleDevelopmentRegion"] as? String == "en-US", "Unexpected development language")
        try require(info["CFBundleLocalizations"] as? [String] == ["en-US", "zh-Hans"], "Unexpected supported languages")
        guard let coreResources = Bundle(url: app.appendingPathComponent("Contents/Resources/PhontoApp_PhontoCore.bundle"))?.resourceURL else {
            throw ToolFailure("Missing PhontoCore resource bundle")
        }
        for language in ["en-US", "zh-Hans"] {
            try require(exists(app.appendingPathComponent("Contents/Resources/\(language).lproj/InfoPlist.strings")), "Missing localized InfoPlist.strings")
            for name in ["Localizable.strings", "Localizable.stringsdict"] {
                try require(exists(coreResources.appendingPathComponent("\(language).lproj/\(name)")), "Missing localization resource: \(language)/\(name)")
            }
        }
    }
    let manifestURL = app.appendingPathComponent(buildManifestPath)
    if !exists(manifestURL) {
        try require(allowLegacy, "Missing BuildManifest.json; rebuild the complete app")
        _ = try treeRecords(app) // Reject symlinks even on an existing legacy backup.
        return info
    }
    let manifest = try readJSON(manifestURL)
    try require(manifest["format_version"] as? Int == 1, "Unsupported build manifest")
    try require(manifest["app_version"] as? String == info["CFBundleShortVersionString"] as? String, "App version mismatch")
    try require(manifest["app_build"] as? String == info["CFBundleVersion"] as? String, "App build mismatch")
    try require(manifest["bundle_identifier"] as? String == bundleID, "Manifest bundle identifier mismatch")
    if !allowLegacy {
        let detached = try readJSON(detachedManifest ?? appManifestURL(app))
        try require(detached["format_version"] as? Int == 1 && detached["bundle_identifier"] as? String == bundleID, "Unrecognized payload manifest")
        guard let recorded = detached["files"] as? [String: Any], let build = detached["build"] as? [String: Any] else {
            throw ToolFailure("Missing signed payload hashes or build provenance")
        }
        let actual = try treeRecords(app)
        try require(try jsonData(recorded) == jsonData(actual), "App payload differs from its detached manifest")
        try require(try string(detached, "app_sha256") == sha(jsonData(actual)), "App tree checksum mismatch")
        try require(try jsonData(build) == jsonData(manifest), "Detached build provenance mismatch")
        try require(try string(detached, "source_sha256") == string(manifest, "source_sha256"), "Detached source checksum mismatch")
    } else {
        _ = try treeRecords(app) // Installer pins copied/legacy bundles by receipt hash.
    }
    let build = try run("/usr/bin/xcrun", ["vtool", "-show-build", app.appendingPathComponent("Contents/MacOS/PhontoManager").path])
    func field(_ name: String) -> Set<String> {
        Set(build.split(separator: "\n").compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            return fields.count == 2 && fields[0] == name ? String(fields[1]) : nil
        })
    }
    try require(field("sdk") == [try string(manifest, "sdk_version")], "Compiled GUI SDK marker mismatch")
    try require(field("minos") == [try string(info, "LSMinimumSystemVersion")], "Minimum macOS version mismatch")
    if let sourceRoot {
        try require(try string(sourceManifest(sourceRoot), "source_sha256") == string(manifest, "source_sha256"), "Bundle does not match the current source snapshot")
        if info["CFBundleDisplayName"] as? String == "Phonto Native" {
            let privatePrefix = Data(sourceRoot.path.utf8)
            for name in ["Contents/MacOS/PhontoManager", "Contents/Helpers/phonto", "Contents/Helpers/PhontoUninstaller.app/Contents/MacOS/PhontoUninstaller"] {
                let binary = try Data(contentsOf: app.appendingPathComponent(name))
                try require(binary.range(of: privatePrefix) == nil, "Binary contains the private build directory; rebuild with prefix mapping")
            }
        }
    }
    // Inspect signatures and complete payload hashes before executing a probe
    // from an external package, including a mounted disk image.
    if !allowLegacy {
        let uninstaller = app.appendingPathComponent("Contents/Helpers/PhontoUninstaller.app/Contents/MacOS/PhontoUninstaller")
        try require(try run(uninstaller.path, ["--self-check"]) == "PhontoUninstaller protocol 1", "Invalid uninstall helper")
    }
    return info
}

func validateAppLanguages(_ app: URL) throws {
    let executable = app.appendingPathComponent("Contents/MacOS/PhontoManager").path
    let cases: [(String, String)] = [
        ("(zh-Hans)", "zh-Hans"), ("(zh-CN)", "zh-Hans"), ("(zh-SG)", "zh-Hans"),
        ("(en-US)", "en-US"), ("(en-GB)", "en-US"), ("(ja, zh-Hans)", "en-US"),
        ("(zh-Hant, zh-Hans)", "en-US"), ("()", "en-US")
    ]
    for (preferences, expected) in cases {
        let output = try run(executable, ["--localization-probe", "-AppleLanguages", preferences])
        guard let report = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any] else {
            throw ToolFailure("Invalid localization probe response")
        }
        try require(report["language"] as? String == expected, "Incorrect primary-language fallback for \(preferences)")
        try require((report["main"] as? [String])?.first == expected, "Main bundle language differs from application language")
        for framework in ["appkit", "avkit"] {
            let actual = (report[framework] as? [String])?.first ?? ""
            try require(expected == "zh-Hans" ? actual.hasPrefix("zh") : actual.hasPrefix("en"), "\(framework) language differs from application language")
        }
        try require(report["sample"] as? String == (expected == "zh-Hans" ? "取消" : "Cancel"), "Localized application text is missing")
        let permission = report["permission"] as? String ?? ""
        try require(!permission.isEmpty && permission != "NSRemovableVolumesUsageDescription", "Localized permission explanation is missing")
        try require(report["persistent_preferences_unchanged"] as? Bool == true, "Language selection changed persistent preferences")
    }
}
