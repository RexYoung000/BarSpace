// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BarSpaceModules",
    defaultLocalization: "zh-Hans",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "BarSpaceCore", targets: ["BarSpaceCore"]),
        .library(name: "BarSpaceSystem", targets: ["BarSpaceSystem"]),
        .library(name: "BarSpaceTransfer", targets: ["BarSpaceTransfer"]),
    ],
    targets: [
        .target(name: "BarSpaceCore", resources: [.process("Resources")]),
        .target(name: "BarSpaceBridge", publicHeadersPath: "include", linkerSettings: [
            .linkedFramework("Foundation"),
            .linkedFramework("IOKit"),
            .linkedFramework("SystemConfiguration"),
        ]),
        .target(name: "BarSpaceSystem", dependencies: ["BarSpaceCore", "BarSpaceBridge"]),
        .target(name: "ArchiveIO", publicHeadersPath: "include", linkerSettings: [.linkedLibrary("archive")]),
        .target(name: "BarSpaceTransfer", dependencies: ["ArchiveIO", "BarSpaceCore"]),
        .executableTarget(name: "StagingCrashProbe", dependencies: ["BarSpaceTransfer"],
                          path: "Tests/StagingCrashProbe"),
        .testTarget(name: "BarSpaceTests", dependencies: [
            "BarSpaceCore", "BarSpaceSystem", "BarSpaceTransfer"
        ]),
    ]
)
