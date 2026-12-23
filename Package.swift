// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CratePrep",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "CratePrepCore"),
        .executableTarget(name: "CratePrep", dependencies: ["CratePrepCore"]),
        .testTarget(name: "CratePrepCoreTests", dependencies: ["CratePrepCore"]),
    ],
    swiftLanguageModes: [.v5]
)
