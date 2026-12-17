// swift-tools-version: 6.0
import PackageDescription

let swift5: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let package = Package(
    name: "MyStorageManager",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "MyStorageManager", targets: ["MyStorageManager"]),
        .executable(name: "msm", targets: ["msm"]),
        .library(name: "MSMCore", targets: ["MSMCore"])
    ],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1")],
    targets: [
        .target(
            name: "MSMCore",
            swiftSettings: swift5,
            linkerSettings: [.linkedLibrary("sqlite3"), .linkedFramework("CoreServices")]
        ),
        .executableTarget(
            name: "msm",
            dependencies: ["MSMCore"],
            swiftSettings: swift5
        ),
        .executableTarget(
            name: "MyStorageManager",
            dependencies: ["MSMCore", .product(name: "Sparkle", package: "Sparkle")],
            swiftSettings: swift5,
            linkerSettings: [.linkedFramework("AppKit"), .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(
            name: "MyStorageManagerTests",
            dependencies: ["MyStorageManager", "MSMCore"],
            swiftSettings: swift5
        ),
        .testTarget(
            name: "MSMCoreTests",
            dependencies: ["MSMCore"],
            swiftSettings: swift5
        )
    ]
)
