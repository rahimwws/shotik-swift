// swift-tools-version: 6.0
// Shotik SDK for iOS: Support chat and product analytics for apps that talk to a Shotik server. Four
// libraries so an app links only what it uses. Zero dependencies.
// Releases are the repo's bare semver tags (0.2.0). No unsafeFlags: SwiftPM refuses them in a package depended on by version.

import PackageDescription

let package = Package(
    name: "Shotik",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "ShotikCore", targets: ["ShotikCore"]),
        .library(name: "ShotikSupport", targets: ["ShotikSupport"]),
        .library(name: "ShotikSupportUI", targets: ["ShotikSupportUI"]),
        .library(name: "ShotikAnalytics", targets: ["ShotikAnalytics"]),
    ],
    targets: [
        .target(name: "ShotikCore", path: "Sources/ShotikCore", resources: [.copy("PrivacyInfo.xcprivacy")]),
        .target(name: "ShotikSupport", dependencies: ["ShotikCore"], path: "Sources/ShotikSupport"),
        .target(name: "ShotikSupportUI", dependencies: ["ShotikCore", "ShotikSupport"], path: "Sources/ShotikSupportUI"),
        .target(name: "ShotikAnalytics", dependencies: ["ShotikCore"], path: "Sources/ShotikAnalytics"),
        .testTarget(name: "ShotikTests", dependencies: ["ShotikCore", "ShotikSupport", "ShotikSupportUI", "ShotikAnalytics"], path: "Tests/ShotikTests"),
    ],
    swiftLanguageModes: [.v6]
)
