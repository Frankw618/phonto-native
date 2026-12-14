// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PhontoApp",
    defaultLocalization: "en-US",
    platforms: [.macOS("26.0")],
    products: [.executable(name: "PhontoManager", targets: ["PhontoManager"]),
               .executable(name: "PhontoUninstaller", targets: ["PhontoUninstaller"]),
               .executable(name: "PhontoAutomationAgent", targets: ["PhontoAutomationAgent"])],
    dependencies: [.package(path: "Vendor/Solar")],
    targets: [
        .target(name: "PhontoCore", dependencies: [.product(name: "Solar", package: "Solar")],
                resources: [.process("Resources")]),
        .executableTarget(name: "PhontoManager", dependencies: ["PhontoCore"],
                          resources: [.copy("Resources/solar-sky-reference.bin")]),
        .executableTarget(name: "PhontoUninstaller", dependencies: ["PhontoCore"]),
        .executableTarget(name: "PhontoAutomationAgent", dependencies: ["PhontoCore"]),
        .testTarget(name: "PhontoCoreTests", dependencies: ["PhontoCore"]),
        .testTarget(name: "PhontoUninstallerTests", dependencies: ["PhontoUninstaller", "PhontoCore"]),
        .testTarget(name: "PhontoManagerTests", dependencies: ["PhontoManager", "PhontoCore"],
                    exclude: ["Resources/README.md", "Resources/regenerate.swift"],
                    resources: [.copy("Resources/solid-4s.mp4"), .copy("Resources/fragmented-duration.mp4"), .copy("Resources/audio-tail.mp4")])
    ]
)
