// swift-tools-version:6.2
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

/// Shared wire-protocol package used by both the macOS sender and the visionOS receiver.
let package = Package(
    name: "NookPlayStreamProtocol",
    platforms: [
        .macOS(.v15),
        .visionOS(.v26),
    ],
    products: [
        .library(
            name: "NookPlayStreamProtocol",
            targets: ["NookPlayStreamProtocol"]
        ),
    ],
    targets: [
        .target(
            name: "NookPlayStreamProtocol",
            swiftSettings: [
                .enableUpcomingFeature("MemberImportVisibility"),
            ]
        ),
    ]
)
