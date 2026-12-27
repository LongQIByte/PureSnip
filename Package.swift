// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PureSnip",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "PureSnipCore",
            targets: ["PureSnipCore"]
        ),
        .executable(
            name: "PureSnip",
            targets: ["PureSnipApp"]
        )
    ],
    targets: [
        .target(
            name: "PureSnipCore",
            path: "Sources/PureSnipCore",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ImageIO"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .executableTarget(
            name: "PureSnipApp",
            dependencies: ["PureSnipCore"],
            path: "Sources/PureSnipApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .executableTarget(
            name: "VisualSnapshotRunner",
            dependencies: ["PureSnipCore"],
            path: "Sources/VisualSnapshotRunner",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ImageIO"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .testTarget(
            name: "PureSnipCoreTests",
            dependencies: ["PureSnipCore"],
            path: "Tests/PureSnipCoreTests"
        )
    ]
)
