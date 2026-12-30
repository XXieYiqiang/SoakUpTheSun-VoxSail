// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VoxSail",
    defaultLocalization: "zh-Hans",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "VoxSail", targets: ["VoxSail"]),
        .executable(name: "VoxSailTarget", targets: ["VoxSailTarget"]),
        .library(name: "SailCore", targets: ["SailCore"])
    ],
    targets: [
        .target(name: "SailCore"),
        .target(name: "MacBridge", dependencies: ["SailCore"]),
        .executableTarget(name: "VoxSail", dependencies: ["SailCore", "MacBridge"]),
        .executableTarget(name: "VoxSailTarget"),
        .testTarget(name: "SailCoreTests", dependencies: ["SailCore", "MacBridge"]),
        .testTarget(name: "VoxSailTests", dependencies: ["VoxSail"])
    ],
    swiftLanguageModes: [.v5]
)
