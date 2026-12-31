// swift-tools-version: 6.0
// Copyright 2026 Google LLC
// Licensed under the Apache License, Version 2.0

import PackageDescription

let package = Package(
    name: "riptide-macos-driver",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "RiptideMacOSDriverCore",
            targets: ["RiptideMacOSDriverCore"]
        ),
        .executable(
            name: "riptide-macos-driver",
            targets: ["RiptideMacOSDriver"]
        ),
    ],
    targets: [
        .target(
            name: "RiptideMacOSDriverCore",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("ImageIO"),
                .linkedFramework("ScreenCaptureKit"),
            ]
        ),
        .executableTarget(
            name: "RiptideMacOSDriver",
            dependencies: ["RiptideMacOSDriverCore"]
        ),
        .testTarget(
            name: "RiptideMacOSDriverTests",
            dependencies: ["RiptideMacOSDriverCore"]
        ),
    ]
)
