// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "SuperspaceMetal",
    platforms: [
        .macOS(.v14),
        .iOS(.v17)
    ],
    products: [
        .library(name: "SuperspaceCore", targets: ["SuperspaceCore"]),
        .executable(name: "superspace", targets: ["SuperspaceMetal"]),
        .executable(name: "superspace-swiftui-host", targets: ["SuperspaceSwiftUIHost"]),
        .executable(name: "superspace-sim-host", targets: ["SuperspaceSimHost"]),
        .executable(name: "superspace-cua-lab", targets: ["SuperspaceCUALab"])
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
                .linkedFramework("AppKit", .when(platforms: [.macOS])),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("CoreText"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("ScreenCaptureKit", .when(platforms: [.macOS])),
                .linkedFramework("IOKit", .when(platforms: [.macOS])),
                .linkedFramework("IOSurface"),
                .linkedFramework("LocalAuthentication"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("ImageIO"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("Vision")
            ]
        ),
        .executableTarget(
            name: "SuperspaceSwiftUIHost",
            dependencies: ["CMachIOSurface"],
            path: "Sources/SuperspaceSwiftUIHost",
            linkerSettings: [
                .linkedFramework("AppKit", .when(platforms: [.macOS])),
                .linkedFramework("SwiftUI"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("IOSurface"),
                .linkedFramework("CoreGraphics")
            ]
        ),
        .target(
            name: "CSimulatorHost",
            path: "Sources/CSimulatorHost",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("AppKit", .when(platforms: [.macOS])),
                .linkedFramework("IOSurface")
            ]
        ),
        .executableTarget(
            name: "SuperspaceSimHost",
            dependencies: ["CMachIOSurface", "CSimulatorHost"],
            path: "Sources/SuperspaceSimHost",
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("IOSurface"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ImageIO"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .executableTarget(
            name: "SuperspaceCUALab",
            dependencies: ["SuperspaceCore"],
            path: "Sources/SuperspaceCUALab",
            linkerSettings: [
                .linkedFramework("AppKit", .when(platforms: [.macOS])),
                .linkedFramework("ApplicationServices", .when(platforms: [.macOS])),
                .linkedFramework("AVFoundation", .when(platforms: [.macOS])),
                .linkedFramework("CoreGraphics", .when(platforms: [.macOS])),
                .linkedFramework("Carbon", .when(platforms: [.macOS])),
                .linkedFramework("Speech", .when(platforms: [.macOS])),
                .linkedFramework("WebKit", .when(platforms: [.macOS]))
            ]
        ),
        .testTarget(
            name: "SuperspaceCoreTests",
            dependencies: ["SuperspaceCore"],
            path: "Tests/SuperspaceCoreTests"
        )
    ]
)
