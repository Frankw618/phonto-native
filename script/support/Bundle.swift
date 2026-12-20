import Foundation

let buildManifestPath = "Contents/Resources/BuildManifest.json"
let automationHelperBundlePath = "Contents/Helpers/PhontoAutomationAgent.app"
let legacyAutomationExecutablePath = "Contents/Helpers/PhontoAutomationAgent"
let nestedAutomationExecutablePath = automationHelperBundlePath + "/Contents/MacOS/PhontoAutomationAgent"
let automationHelperBundleID = "local.frank.phonto.manager.automation"

func automationUsesAppWrapper(_ version: String) -> Bool {
    version.compare("0.12.1", options: .numeric) != .orderedAscending
}

func automationExecutablePath(_ version: String) -> String {
    automationUsesAppWrapper(version) ? nestedAutomationExecutablePath : legacyAutomationExecutablePath
}

/// Versioned payload layout is part of the installation contract. Old bundles
/// are checked as old bundles, not accepted through a permissive path fallback.
func validateAutomationPayload(_ app: URL, info: [String: Any]) throws -> String? {
    let version = try string(info, "CFBundleShortVersionString")
    let hasAutomation = version.compare("0.11.0", options: .numeric) != .orderedAscending
    let hasProbe = version.compare("0.12.0", options: .numeric) != .orderedAscending
    let launchAgents = app.appendingPathComponent("Contents/Library/LaunchAgents")
    let agentPlist = launchAgents.appendingPathComponent("local.frank.phonto.manager.automation.plist")
    let probePlist = launchAgents.appendingPathComponent("local.frank.phonto.manager.location-probe.plist")
    guard hasAutomation else {
        for path in [app.appendingPathComponent(legacyAutomationExecutablePath), app.appendingPathComponent(automationHelperBundlePath), agentPlist, probePlist] {
            try require(!exists(path), "Pre-automation app contains an unexpected automation payload")
        }
        return nil
    }
    let nested = automationUsesAppWrapper(version)
    let executablePath = automationExecutablePath(version)
    try require(!exists(app.appendingPathComponent(nested ? legacyAutomationExecutablePath : automationHelperBundlePath)),
                "Ambiguous or incompatible automation helper layout")
    try require(fm.isExecutableFile(atPath: app.appendingPathComponent(executablePath).path), "Missing automation helper")
    if nested {
        let helper = app.appendingPathComponent(automationHelperBundlePath)
        let helperInfo = try plist(helper.appendingPathComponent("Contents/Info.plist"))
        try require(helperInfo["CFBundleIdentifier"] as? String == automationHelperBundleID &&
                    helperInfo["CFBundleExecutable"] as? String == "PhontoAutomationAgent" &&
                    helperInfo["CFBundlePackageType"] as? String == "APPL", "Invalid automation helper application identity")
        for key in ["CFBundleShortVersionString", "CFBundleVersion", "LSMinimumSystemVersion"] {
            try require(try string(helperInfo, key) == string(info, key), "Automation helper \(key) differs from its containing app")
        }
        try require(helperInfo["LSUIElement"] as? Bool == true && helperInfo["LSBackgroundOnly"] == nil &&
                    helperInfo["NSPrincipalClass"] as? String == "NSApplication", "Helper must support explicit foreground authorization")
        try require(helperInfo["CFBundleDevelopmentRegion"] as? String == "en-US" &&
                    helperInfo["CFBundleLocalizations"] as? [String] == ["en-US", "zh-Hans"], "Invalid helper localizations")
        for key in ["NSLocationUsageDescription", "NSLocationWhenInUseUsageDescription"] {
            _ = try string(helperInfo, key)
        }
        for language in ["en-US", "zh-Hans"] {
            let localized = try plist(helper.appendingPathComponent("Contents/Resources/\(language).lproj/InfoPlist.strings"))
            for key in ["CFBundleDisplayName", "CFBundleName", "NSLocationUsageDescription", "NSLocationWhenInUseUsageDescription"] {
                _ = try string(localized, key)
            }
        }
        try require(exists(helper.appendingPathComponent("Contents/Resources/PhontoApp_PhontoCore.bundle")), "Missing helper shared resources")
        for name in ["Assets.car", "AppIcon.icns"] {
            try require(exists(helper.appendingPathComponent("Contents/Resources/\(name)")), "Missing helper icon resource")
        }
    }
    let agent = try plist(agentPlist)
    try require(agent["Label"] as? String == "local.frank.phonto.manager.automation", "Unexpected automation service label")
    try require(agent["BundleProgram"] as? String == executablePath, "Automation helper must resolve inside its app bundle")
    try require(agent["LimitLoadToSessionType"] as? String == "Aqua", "Automation must use the logged-in user's GUI session")
    try require(agent["Program"] == nil && agent["ProgramArguments"] == nil, "Unexpected external automation executable")
    if hasProbe {
        let probe = try plist(probePlist)
        try require(probe["Label"] as? String == "local.frank.phonto.manager.location-probe" &&
                    probe["BundleProgram"] as? String == executablePath &&
                    probe["ProgramArguments"] as? [String] == ["PhontoAutomationAgent", "--location-probe"] &&
                    probe["KeepAlive"] == nil, "Invalid isolated location-probe service")
        _ = try string(info, "NSLocationUsageDescription")
        _ = try string(info, "NSLocationWhenInUseUsageDescription")
    } else { try require(!exists(probePlist), "Legacy app contains an unsupported location probe") }
    return executablePath
}

func appManifestURL(_ app: URL) -> URL { URL(fileURLWithPath: app.path + ".manifest.json") }

func createBuildManifest(root: URL, app: URL, configuration: String, expectedSourceHash: String) throws {
    let source = try sourceManifest(root)
    try require(try string(source, "source_sha256") == expectedSourceHash, "Source changed while compiling; rebuild before delivery")
    let info = try plist(app.appendingPathComponent("Contents/Info.plist"))
    let signing = try SigningMode.forBuild(app)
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
        "signing": signing.label,
        "signing_mode": signing.rawValue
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
func validateApp(_ app: URL, allowLegacy: Bool = false, sourceRoot: URL? = nil, detachedManifest: URL? = nil,
                 requirePersonalSigner: Bool = false) throws -> [String: Any] {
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
    let automationPath = try validateAutomationPayload(app, info: info)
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
    if let version = info["CFBundleShortVersionString"] as? String,
       version.compare("0.15.1", options: .numeric) != .orderedAscending {
        guard let managerResources = Bundle(url: app.appendingPathComponent(
            "Contents/Resources/PhontoApp_PhontoManager.bundle"))?.resourceURL else {
            throw ToolFailure("Missing PhontoManager sky reference resource bundle")
        }
        let resource = managerResources.appendingPathComponent("solar-sky-reference.bin")
        try require(exists(resource), "Missing offline sky reference")
        if let sourceRoot {
            let source = sourceRoot.appendingPathComponent(
                "macos/PhontoApp/Sources/PhontoManager/Resources/solar-sky-reference.bin")
            try require(sha(Data(contentsOf: resource)) == sha(Data(contentsOf: source)),
                        "Bundled sky reference differs from corresponding source")
        }
    }
    let manifestURL = app.appendingPathComponent(buildManifestPath)
    let version = try string(info, "CFBundleShortVersionString")
    if !exists(manifestURL) {
        try require(allowLegacy && !requirePersonalSigner && !SigningMode.requiresMode(version),
                    "Missing BuildManifest.json; rebuild the complete app")
        _ = try treeRecords(app) // Reject symlinks even on an existing legacy backup.
        return info
    }
    let manifest = try readJSON(manifestURL)
    try require(manifest["format_version"] as? Int == 1, "Unsupported build manifest")
    try require(manifest["app_version"] as? String == info["CFBundleShortVersionString"] as? String, "App version mismatch")
    try require(manifest["app_build"] as? String == info["CFBundleVersion"] as? String, "App build mismatch")
    try require(manifest["bundle_identifier"] as? String == bundleID, "Manifest bundle identifier mismatch")
    try SigningMode.validate(app, version: version, manifest: manifest, automationPath: automationPath,
                             requirePersonalSigner: requirePersonalSigner)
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
            var binaryNames = ["Contents/MacOS/PhontoManager", "Contents/Helpers/phonto", "Contents/Helpers/PhontoUninstaller.app/Contents/MacOS/PhontoUninstaller"]
            if let automationPath { binaryNames.append(automationPath) }
            for name in binaryNames {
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
        if let automationPath {
            let probe = try run(app.appendingPathComponent(automationPath).path, ["--self-check"])
            let report = try JSONSerialization.jsonObject(with: Data(probe.utf8)) as? [String: Any]
            try require(report?["automation_version"] as? Int == 1 && report?["selection_protocol_version"] as? Int == 1,
                        "Invalid automation helper protocol")
        }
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

/// Metadata-only fixtures do not execute binaries or inspect user data.
func automationPayloadSelfTest() throws {
    let root = fm.temporaryDirectory.appendingPathComponent("phonto-helper-payload-\(UUID().uuidString)")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let app = root.appendingPathComponent("Phonto.app")
    func put(_ path: String, _ bytes: Data, executable: Bool = false) throws {
        let target = app.appendingPathComponent(path)
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: target)
        if executable { try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path) }
    }
    func putPlist(_ path: String, _ value: [String: Any]) throws {
        try put(path, PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0))
    }
    func expectRejected(_ message: String, _ action: () throws -> Void) throws {
        var rejected = false
        do { try action() } catch { rejected = true }
        try require(rejected, message)
    }
    var info: [String: Any] = ["CFBundleShortVersionString": "0.12.1", "CFBundleVersion": "38", "LSMinimumSystemVersion": "26.0",
        "NSLocationUsageDescription": "Fixture", "NSLocationWhenInUseUsageDescription": "Fixture"]
    var helperInfo = info
    helperInfo.merge(["CFBundleIdentifier": automationHelperBundleID, "CFBundleExecutable": "PhontoAutomationAgent",
        "CFBundlePackageType": "APPL", "CFBundleDevelopmentRegion": "en-US", "CFBundleLocalizations": ["en-US", "zh-Hans"],
        "LSUIElement": true, "NSPrincipalClass": "NSApplication"], uniquingKeysWith: { _, value in value })
    let helperInfoPath = automationHelperBundlePath + "/Contents/Info.plist"
    try putPlist(helperInfoPath, helperInfo)
    try put(nestedAutomationExecutablePath, Data("Synthetic fixture; never execute.".utf8), executable: true)
    for name in ["Assets.car", "AppIcon.icns", "PhontoApp_PhontoCore.bundle/Contents/Info.plist"] {
        try put(automationHelperBundlePath + "/Contents/Resources/" + name, Data("fixture".utf8))
    }
    for language in ["en-US", "zh-Hans"] {
        try putPlist(automationHelperBundlePath + "/Contents/Resources/\(language).lproj/InfoPlist.strings",
                     ["CFBundleDisplayName": "Fixture", "CFBundleName": "Fixture", "NSLocationUsageDescription": "Fixture",
                      "NSLocationWhenInUseUsageDescription": "Fixture"])
    }
    let productionPath = "Contents/Library/LaunchAgents/local.frank.phonto.manager.automation.plist"
    let probePath = "Contents/Library/LaunchAgents/local.frank.phonto.manager.location-probe.plist"
    var production: [String: Any] = ["Label": "local.frank.phonto.manager.automation", "BundleProgram": nestedAutomationExecutablePath,
                                    "LimitLoadToSessionType": "Aqua"]
    var probe: [String: Any] = ["Label": "local.frank.phonto.manager.location-probe", "BundleProgram": nestedAutomationExecutablePath,
                               "ProgramArguments": ["PhontoAutomationAgent", "--location-probe"]]
    try putPlist(productionPath, production); try putPlist(probePath, probe)
    try require(try validateAutomationPayload(app, info: info) == nestedAutomationExecutablePath, "Valid wrapper metadata rejected")
    for (key, value) in [("CFBundleIdentifier", bundleID), ("CFBundleVersion", "999"), ("NSLocationUsageDescription", "")] {
        var invalid = helperInfo; invalid[key] = value
        try putPlist(helperInfoPath, invalid)
        try expectRejected("Invalid helper metadata accepted") { _ = try validateAutomationPayload(app, info: info) }
    }
    try putPlist(helperInfoPath, helperInfo)
    try put(legacyAutomationExecutablePath, Data("ambiguous".utf8), executable: true)
    try expectRejected("Dual automation payloads accepted") { _ = try validateAutomationPayload(app, info: info) }
    try fm.removeItem(at: app.appendingPathComponent(legacyAutomationExecutablePath))
    production["BundleProgram"] = "../outside"
    try putPlist(productionPath, production)
    try expectRejected("External helper path accepted") { _ = try validateAutomationPayload(app, info: info) }
    production["BundleProgram"] = nestedAutomationExecutablePath
    try putPlist(productionPath, production)
    info["CFBundleShortVersionString"] = "0.12.0"
    try expectRejected("Wrapper mislabeled as legacy accepted") { _ = try validateAutomationPayload(app, info: info) }
    try fm.moveItem(at: app.appendingPathComponent(nestedAutomationExecutablePath), to: app.appendingPathComponent(legacyAutomationExecutablePath))
    try fm.removeItem(at: app.appendingPathComponent(automationHelperBundlePath))
    production["BundleProgram"] = legacyAutomationExecutablePath; probe["BundleProgram"] = legacyAutomationExecutablePath
    try putPlist(productionPath, production); try putPlist(probePath, probe)
    try require(try validateAutomationPayload(app, info: info) == legacyAutomationExecutablePath, "Actual bare-helper payload rejected")
    info["CFBundleShortVersionString"] = "0.10.2"
    try expectRejected("Pre-automation version accepted an automation payload") { _ = try validateAutomationPayload(app, info: info) }
    for path in [legacyAutomationExecutablePath, productionPath, probePath] { try fm.removeItem(at: app.appendingPathComponent(path)) }
    try require(try validateAutomationPayload(app, info: info) == nil, "Valid pre-automation layout rejected")
    print("Automation payload fixtures passed: wrapper identity, purpose strings, version, dual payloads, path constraints and real legacy layouts")
}
