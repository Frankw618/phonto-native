import Foundation

do {
    let args = Array(CommandLine.arguments.dropFirst())
    func path(_ index: Int) throws -> URL {
        try require(args.count > index, "Missing command argument")
        return URL(fileURLWithPath: args[index]).standardizedFileURL
    }
    switch args.first {
    case "source-manifest":
        try require(args.count == 3, "source-manifest ROOT OUTPUT")
        try writeJSON(sourceManifest(path(1)), path(2))
    case "build-manifest":
        try require(args.count == 5, "build-manifest ROOT APP CONFIGURATION EXPECTED_SOURCE_SHA256")
        try createBuildManifest(root: path(1), app: path(2), configuration: args[3], expectedSourceHash: args[4])
    case "seal-manifest":
        try require(args.count == 2, "seal-manifest APP")
        try sealAppManifest(path(1))
    case "verify-personal-signing":
        try require(args.count == 2, "verify-personal-signing APP")
        try SigningMode.verifyPersonalSigning(path(1))
        print("Verified the selected Apple Development signature on the app and its three bundled tools")
    case "verify-bundle":
        try require(args.count == 2 || args.count == 3, "verify-bundle APP [SOURCE_ROOT]")
        let info = try validateApp(path(1), sourceRoot: args.count == 3 ? path(2) : nil)
        if info["CFBundleLocalizations"] != nil { try validateAppLanguages(path(1)) }
        print("Bundle signature, payload hashes, SDK marker and version verified")
    case "archive":
        try require(args.count == 3, "archive ROOT OUTPUT_DIRECTORY")
        try archiveSource(path(1), outputDirectory: path(2))
    case "install":
        try require(args.count == 5, "install SOURCE_APP TARGET_APP BACKUP_DIRECTORY STATE_ROOT")
        print(try installApp(source: path(1), target: path(2), backups: path(3), stateRoot: path(4)))
    case "rollback":
        try require(args.count == 4, "rollback TARGET_APP BACKUP_DIRECTORY STATE_ROOT")
        print(try rollbackApp(target: path(1), backups: path(2), stateRoot: path(3)))
    case "test-automation-retirement":
        try require(args.count == 1, "test-automation-retirement")
        try automationRetirementSelfTest()
    case "test-installer":
        try require(args.count == 2, "test-installer APP")
        try installerSelfTest(path(1))
    case "test-dmg":
        try require(args.count == 2, "test-dmg APP")
        try diskImageSelfTest(path(1))
    case "create-dmg":
        try require(args.count == 4, "create-dmg APP MANIFEST OUTPUT")
        try createDiskImage(app: path(1), manifest: path(2), output: path(3))
        print("Disk image created and verified")
    case "verify-dmg":
        try require(args.count == 3 || args.count == 4, "verify-dmg DMG MANIFEST [SOURCE_ROOT]")
        try verifyDiskImage(path(1), manifest: path(2), sourceRoot: args.count == 4 ? path(3) : nil)
        print("Disk-image contents, signature, external manifest and mount cleanup verified")
    case "cleanup":
        try require(args.count == 3 && ["--dry-run", "--apply"].contains(args[2]), "cleanup ROOT [--dry-run|--apply]")
        try cleanupRepository(path(1), apply: args[2] == "--apply")
    case "test-cleanup":
        try require(args.count == 1, "test-cleanup")
        try cleanupSelfTest()
    default:
        throw ToolFailure("Internal maintenance tool: source-manifest, build-manifest, seal-manifest, verify-personal-signing, verify-bundle, create-dmg, verify-dmg, test-dmg, archive, install, rollback, test-installer, cleanup, test-cleanup")
    }
} catch {
    FileHandle.standardError.write(Data("Phonto maintenance: \(error)\n".utf8))
    exit(1)
}
