// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "OthermillNative",
    platforms: [.macOS(.v13)],
    targets: [
        .target(
            name: "OthermillCore",
            resources: [
                .copy("Resources/NC"),
                .copy("Resources/Settings")
            ]
        ),
        .executableTarget(
            name: "othermill-cli",
            dependencies: ["OthermillCore"]
        ),
        .executableTarget(
            name: "OthermillApp",
            dependencies: ["OthermillCore"]
        ),
        .executableTarget(
            name: "OthermillCoreTests",
            dependencies: ["OthermillCore"],
            path: "Tests/OthermillCoreTests"
        )
    ]
)
