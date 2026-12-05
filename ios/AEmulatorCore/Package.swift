// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AEmulatorCore",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "AEmulatorCore", targets: ["AEmulatorCore"])
    ],
    targets: [
        .target(name: "AEmulatorCore"),
        .testTarget(name: "AEmulatorCoreTests", dependencies: ["AEmulatorCore"])
    ]
)
