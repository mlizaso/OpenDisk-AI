// swift-tools-version: 6.0
import PackageDescription

// Run the same engine and workflow tests without launching the macOS application.
// Xcode remains responsible for the app bundles, assets, entitlements and UI tests.
let package = Package(
    name: "OpenDisk",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "OpenDisk", path: "OpenDisk", exclude: ["Resources"]),
        .testTarget(name: "OpenDiskTests", dependencies: ["OpenDisk"], path: "OpenDiskTests")
    ]
)
