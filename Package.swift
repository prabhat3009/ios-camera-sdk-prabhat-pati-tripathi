// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "CameraSession",
    platforms: [
        // AVCaptureDevice.formats and related APIs require iOS 13+.
        // macOS support is excluded because AVCaptureSession on macOS
        // has a different device discovery API surface.
        .iOS(.v13)
    ],
    products: [
        // The primary Swift library product.
        .library(
            name: "CameraSession",
            targets: ["CameraSession"]
        ),
        // The Objective-C / C-callable shim, suitable for linking from C or C++ TUs.
        .library(
            name: "CameraShim",
            targets: ["CameraShim"]
        )
    ],
    targets: [
        // MARK: - Core Swift Target
        .target(
            name: "CameraSession",
            path: "Sources/CameraSession",
            swiftSettings: [
                // Enforce strict concurrency so callers catch data-race issues at compile time.
                .enableExperimentalFeature("StrictConcurrency")
            ]
        ),

        // MARK: - Objective-C Shim Target
        // Depends on CameraSession so the linker can resolve the Swift symbols.
        .target(
            name: "CameraShim",
            dependencies: ["CameraSession"],
            path: "Sources/CameraShim",
            publicHeadersPath: "include"
        ),

        // MARK: - Unit Tests
        .testTarget(
            name: "CameraSessionTests",
            dependencies: ["CameraSession"],
            path: "Tests/CameraSessionTests"
        )
    ]
)
