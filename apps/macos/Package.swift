// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "SuperspaceMetal",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "SuperspaceCore", targets: ["SuperspaceCore"]),
        .executable(name: "superspace-metal", targets: ["SuperspaceMetal"]),
        .executable(name: "superspace-swiftui-host", targets: ["SuperspaceSwiftUIHost"])
    ],
    targets: [
        .target(
            name: "CMachIOSurface",
            path: "Sources/CMachIOSurface",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("IOSurface")
            ]
        ),
        .target(
            name: "SuperspaceCore",
            path: "Sources/SuperspaceCore",
            linkerSettings: [
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("CoreText"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("ImageIO"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .executableTarget(
            name: "SuperspaceMetal",
            dependencies: ["SuperspaceCore", "CMachIOSurface"],
            path: "Sources/SuperspaceMetal",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("CoreText"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("IOSurface"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("ImageIO"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .executableTarget(
            name: "SuperspaceSwiftUIHost",
            dependencies: ["CMachIOSurface"],
            path: "Sources/SuperspaceSwiftUIHost",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("IOSurface"),
                .linkedFramework("CoreGraphics")
            ]
        ),
        .testTarget(
            name: "SuperspaceCoreTests",
            dependencies: ["SuperspaceCore"],
            path: "Tests/SuperspaceCoreTests"
        )
    ]
)
