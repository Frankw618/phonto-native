import Foundation
import Security

let backendSigningID = "local.frank.phonto.backend"
let uninstallerBundlePath = "Contents/Helpers/PhontoUninstaller.app"

/// Signing identity is local build input. Only the mode and a nonpersonal
/// description go in either manifest. Verification needs no private key.
enum SigningMode: String {
    case adhoc, development

    var label: String {
        switch self {
        case .adhoc: "ad-hoc local build; not Developer ID signed or notarized"
        case .development: "Apple Development local build; not Developer ID signed or notarized"
        }
    }

    private static func selectedLeaf() throws -> String {
        guard let value = ProcessInfo.processInfo.environment["PHONTO_SIGNING_SHA1"],
              value.utf8.count == 40, value.utf8.allSatisfy({ (48...57).contains($0) ||
                  (65...70).contains($0) || (97...102).contains($0) }) else {
            throw ToolFailure("Missing or malformed Apple Development identity selector")
        }
        return value
    }

    static func forBuild(_ app: URL) throws -> SigningMode {
        let environment = ProcessInfo.processInfo.environment
        guard let mode = SigningMode(rawValue: environment["PHONTO_SIGNING_MODE"] ?? "adhoc") else {
            throw ToolFailure("Unknown build signing mode")
        }
        // The outer signature cannot exist until BuildManifest is written.
        // Check every nested executable before making any backend probe.
        let helper = app.appendingPathComponent(automationHelperBundlePath)
        let signer = try mode.inspect(helper, identifier: automationHelperBundleID,
                                      expectedLeaf: mode == .development ? selectedLeaf() : nil)
        try mode.checkTools(app, expected: signer)
        return mode
    }

    /// Independent of build settings and user keychain access. No app code
    /// runs in this preflight, including the normal bundle verification probes.
    static func verifyPersonalSigning(_ app: URL) throws {
        let info = try plist(app.appendingPathComponent("Contents/Info.plist"))
        let manifest = try readJSON(app.appendingPathComponent(buildManifestPath))
        let automationPath = try validateAutomationPayload(app, info: info)
        try validate(app, version: string(info, "CFBundleShortVersionString"), manifest: manifest,
                     automationPath: automationPath, requirePersonalSigner: true)
    }

    static func validate(_ app: URL, version: String, manifest: [String: Any], automationPath: String?,
                         requirePersonalSigner: Bool = false) throws {
        if requirePersonalSigner {
            try require(automationPath == nestedAutomationExecutablePath && manifest["signing_mode"] as? String == development.rawValue,
                        "Personal installation requires the Apple Development app and its nested helper")
        }
        try validate(app, version: version, manifest: manifest, automationPath: automationPath,
                     expectedLeaf: requirePersonalSigner ? selectedLeaf() : nil)
    }

    fileprivate static func validate(_ app: URL, version: String, manifest: [String: Any], automationPath: String?,
                                     expectedLeaf: String?) throws {
        // Historical ad-hoc packages predate the mode field and used a
        // linker-derived backend identifier. Keep the original rollback path.
        if manifest["signing_mode"] == nil && !requiresMode(version) {
            try require(manifest["signing"] == nil || manifest["signing"] as? String == adhoc.label,
                        "Invalid legacy signing description")
            _ = try adhoc.inspect(app, identifier: bundleID)
            return
        }
        guard let value = manifest["signing_mode"] as? String, let mode = SigningMode(rawValue: value),
              manifest["signing"] as? String == mode.label else {
            throw ToolFailure("Missing or inconsistent signing mode in BuildManifest")
        }
        let signer = try mode.inspect(app, identifier: bundleID, expectedLeaf: expectedLeaf)
        if let automationPath {
            let relative = automationPath == nestedAutomationExecutablePath ? automationHelperBundlePath : automationPath
            try require(try mode.inspect(app.appendingPathComponent(relative), identifier: automationHelperBundleID) == signer,
                        "Automation helper signer differs from the manager")
        }
        try mode.checkTools(app, expected: signer)
    }

    static func requiresMode(_ version: String) -> Bool {
        version.compare("0.23.1", options: .numeric) != .orderedAscending
    }

    private func checkTools(_ app: URL, expected: Signer?) throws {
        for (path, identifier) in [("Contents/Helpers/phonto", backendSigningID),
                                   (uninstallerBundlePath, "local.frank.phonto.uninstaller")] {
            try require(try inspect(app.appendingPathComponent(path), identifier: identifier) == expected,
                        "Bundled tool signer differs from the manager or automation helper")
        }
    }

    private struct Signer: Equatable {
        let team: String
        let certificate: Data
    }

    private func inspect(_ url: URL, identifier: String, expectedLeaf: String? = nil) throws -> Signer? {
        var code: SecStaticCode?
        var dictionary: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &dictionary) == errSecSuccess,
              let info = dictionary as? [String: Any], info[kSecCodeInfoIdentifier as String] as? String == identifier,
              let flags = info[kSecCodeInfoFlags as String] as? UInt32 else {
            throw ToolFailure("Missing or incorrect signing identifier for \(url.lastPathComponent)")
        }
        let isAdHoc = flags & SecCodeSignatureFlags.adhoc.rawValue != 0
        try require(isAdHoc == (self == .adhoc), "Unexpected signing mode for \(url.lastPathComponent)")
        if isAdHoc { return nil }

        // Validate Apple's anchor in addition to checking the leaf type. A
        // self-issued certificate with a matching common name is insufficient.
        var rule = "anchor apple generic"
        if let expectedLeaf {
            rule += " and certificate leaf = H\"\(expectedLeaf)\""
        }
        var requirement: SecRequirement?
        var commonName: CFString?
        let checks = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, checks, requirement) == errSecSuccess,
              let team = info[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty,
              let leaf = (info[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first,
              SecCertificateCopyCommonName(leaf, &commonName) == errSecSuccess, let commonName,
              (commonName as String).hasPrefix("Apple Development: ") else {
            throw ToolFailure("Expected an Apple Development signature for \(url.lastPathComponent)")
        }
        return Signer(team: team, certificate: SecCertificateCopyData(leaf) as Data)
    }
}

/// Test policy separately from payload tamper checks. Wrong declarations
/// must fail even if an otherwise valid signature and manifest are present.
func signingPolicySelfTest(_ app: URL, adHocFixture: URL, root: URL) throws {
    func expectFailure(_ scenario: String, _ body: () throws -> Void) throws {
        do { try body() } catch { return }
        throw ToolFailure("Signing fixture accepted \(scenario)")
    }
    let declared = try readJSON(adHocFixture.appendingPathComponent(buildManifestPath))
    func check(_ mode: String?, _ label: String) throws {
        var manifest = declared
        manifest["signing_mode"] = mode
        manifest["signing"] = label
        try SigningMode.validate(adHocFixture, version: "0.23.1", manifest: manifest, automationPath: nestedAutomationExecutablePath)
    }
    try check("adhoc", SigningMode.adhoc.label)
    try expectFailure("missing signing mode") { try check(nil, SigningMode.adhoc.label) }
    try expectFailure("unknown signing mode") { try check("unknown", SigningMode.adhoc.label) }
    try expectFailure("incorrect signing description") { try check("adhoc", SigningMode.development.label) }
    try expectFailure("false Apple Development claim") { try check("development", SigningMode.development.label) }
    try expectFailure("ad-hoc staging for a personal installation") {
        try validateApp(adHocFixture, allowLegacy: true, requirePersonalSigner: true)
    }
    let mixed = root.appendingPathComponent("Fixture-signing.app")
    try copyApp(adHocFixture, mixed)
    let backend = mixed.appendingPathComponent("Contents/Helpers/phonto")
    try run("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", "local.invalid.fixture", backend.path])
    try signApp(mixed)
    try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", mixed.path])
    try expectFailure("unexpected backend identifier") { try sealAppManifest(mixed) }
    let candidate = try readJSON(app.appendingPathComponent(buildManifestPath))
    if candidate["signing_mode"] as? String == SigningMode.development.rawValue {
        try expectFailure("wrong Apple Development certificate") {
            try SigningMode.validate(app, version: string(candidate, "app_version"), manifest: candidate,
                                     automationPath: nestedAutomationExecutablePath, expectedLeaf: String(repeating: "0", count: 40))
        }
        try fm.removeItem(at: backend)
        try fm.copyItem(at: app.appendingPathComponent("Contents/Helpers/phonto"), to: backend)
        try signApp(mixed)
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", mixed.path])
        try expectFailure("mixed backend and manager signatures") { try sealAppManifest(mixed) }
    }
    print("Signing policy fixtures passed for the candidate and ad-hoc installer variants")
}
