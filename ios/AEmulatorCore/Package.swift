// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AEmulatorCore",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "AEmulatorCore", targets: ["AEmulatorCore"]),
        .executable(name: "RecoveryZipTool", targets: ["RecoveryZipTool"]),
        .executable(name: "CompatFixtureTool", targets: ["CompatFixtureTool"]),
        .executable(name: "SystemImageTool", targets: ["SystemImageTool"]),
        .executable(name: "GenericBootTool", targets: ["GenericBootTool"]),
        .executable(name: "SnapshotTool", targets: ["SnapshotTool"])
    ],
    targets: [
        .systemLibrary(name: "CZlib", path: "Sources/CZlib"),
        .target(name: "AEmulatorCore", dependencies: ["CZlib"], resources: [.process("Resources")]),
        .executableTarget(name: "RecoveryZipTool", dependencies: ["AEmulatorCore"]),
        .executableTarget(name: "CompatFixtureTool", dependencies: ["AEmulatorCore"]),
        .executableTarget(name: "SystemImageTool", dependencies: ["AEmulatorCore"]),
        .executableTarget(name: "GenericBootTool", dependencies: ["AEmulatorCore"]),
        .executableTarget(name: "SnapshotTool", dependencies: ["AEmulatorCore"]),
        .testTarget(name: "AEmulatorCoreTests", dependencies: ["AEmulatorCore", "CZlib"], exclude: ["Fixtures"])
    ]
)
