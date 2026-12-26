// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CratePrep",
    platforms: [.macOS(.v15)],
    dependencies: [
        // The rekordbox database is encrypted: the SQLite that ships with macOS cannot open it.
        .package(url: "https://github.com/sqlcipher/SQLCipher.swift", exact: "4.22.0"),
    ],
    targets: [
        .target(name: "CratePrepCore", dependencies: [.product(name: "SQLCipher", package: "SQLCipher.swift")]),
        .executableTarget(name: "CratePrep", dependencies: ["CratePrepCore"], linkerSettings: [
            // Next to the executable during development, in Frameworks once the app is built.
            .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path", "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
        ]),
        .testTarget(name: "CratePrepCoreTests", dependencies: ["CratePrepCore", .product(name: "SQLCipher", package: "SQLCipher.swift")]),
    ],
    swiftLanguageModes: [.v5]
)
