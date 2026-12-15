// swift-tools-version: 5.9
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

let package = Package(
    name: "TripleLindy",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "TripleLindyCore", targets: ["TripleLindyCore"]),
        .executable(name: "TripleLindyApp", targets: ["TripleLindyApp"]),
        .executable(name: "triplelindy", targets: ["triplelindy-cli"]),
    ],
    targets: [
        .target(
            name: "TripleLindyCore",
            path: "Sources/TripleLindyCore",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Speech"),
            ]
        ),
        .executableTarget(
            name: "TripleLindyApp",
            dependencies: ["TripleLindyCore"],
            path: "Sources/TripleLindyApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("SwiftUI"),
            ]
        ),
        .executableTarget(
            name: "triplelindy-cli",
            dependencies: ["TripleLindyCore"],
            path: "Sources/triplelindy-cli"
        ),
        .testTarget(
            name: "TripleLindyTests",
            dependencies: ["TripleLindyCore"],
            path: "Tests/TripleLindyTests"
        ),
    ]
)
