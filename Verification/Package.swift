// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BarSpaceVerification",
    platforms: [.macOS(.v14)],
    dependencies: [.package(name: "BarSpaceModules", path: "../Modules")],
    targets: [
        .executableTarget(name: "AwakeProbe", dependencies: [
            .product(name: "BarSpaceCore", package: "BarSpaceModules"),
            .product(name: "BarSpaceSystem", package: "BarSpaceModules")
        ]),
        .executableTarget(name: "CounterCheck", dependencies: [
            .product(name: "BarSpaceCore", package: "BarSpaceModules"),
            .product(name: "BarSpaceSystem", package: "BarSpaceModules"),
        ]),
        .executableTarget(name: "WipeProbe", dependencies: [
            .product(name: "BarSpaceCore", package: "BarSpaceModules"),
            .product(name: "BarSpaceSystem", package: "BarSpaceModules"),
        ]),
        .executableTarget(name: "TransferProbe", dependencies: [
            .product(name: "BarSpaceTransfer", package: "BarSpaceModules")
        ]),
    ]
)
