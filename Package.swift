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
            dependencies: ["MSMCore"],
            swiftSettings: swift5,
            linkerSettings: [.linkedFramework("AppKit")]
        ),
        .testTarget(
            name: "MSMCoreTests",
            dependencies: ["MSMCore"],
            swiftSettings: swift5
        )
    ]
)
