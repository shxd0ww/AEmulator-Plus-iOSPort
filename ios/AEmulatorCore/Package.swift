// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AEmulatorCore",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "AEmulatorCore", targets: ["AEmulatorCore"]),
        .executable(name: "RecoveryZipTool", targets: ["RecoveryZipTool"])
    ],
    targets: [
        .systemLibrary(name: "CZlib", path: "Sources/CZlib"),
        .target(name: "AEmulatorCore", dependencies: ["CZlib"]),
        .executableTarget(name: "RecoveryZipTool", dependencies: ["AEmulatorCore"]),
        .testTarget(name: "AEmulatorCoreTests", dependencies: ["AEmulatorCore", "CZlib"])
    ]
)
