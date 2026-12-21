// swift-tools-version: 6.0
import PackageDescription

// Platforms are exactly the ones CI builds: macOS (swift build + swift test) and iOS Simulator
// (xcodebuild of both modules).
let package = Package(
    name: "AuthoredSync",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "AuthoredSync", targets: ["AuthoredSync"]),
        .library(name: "AuthoredSyncUI", targets: ["AuthoredSyncUI"]),
    ],
    targets: [
        .target(name: "AuthoredSync"),
        .target(name: "AuthoredSyncUI", dependencies: ["AuthoredSync"]),
        .testTarget(name: "AuthoredSyncTests", dependencies: ["AuthoredSync"]),
        .testTarget(name: "AuthoredSyncUITests", dependencies: ["AuthoredSyncUI", "AuthoredSync"]),
    ]
)
