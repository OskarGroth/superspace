// swift-tools-version: 6.0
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
        .executable(name: "superspace-sim-host", targets: ["SuperspaceSimHost"])
    ],
    dependencies: [
        .package(url: "https://github.com/OskarGroth/ZeroKit.git", revision: "fe4a1dccf9ad33b7bb3f19df1287c197a8d768c4")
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
            dependencies: [
                .product(name: "ZeroKitCore", package: "ZeroKit"),
                .product(name: "ZeroKitUI", package: "ZeroKit")
            ],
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
            dependencies: [
                "SuperspaceCore",
                "CMachIOSurface",
                .product(name: "ZeroKitMac", package: "ZeroKit"),
                .product(name: "ZeroKitUI", package: "ZeroKit")
            ],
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
        .testTarget(
            name: "SuperspaceCoreTests",
            dependencies: [
                "SuperspaceCore",
                .product(name: "ZeroKitCore", package: "ZeroKit"),
                .product(name: "ZeroKitUI", package: "ZeroKit"),
                .product(name: "ZeroKitMac", package: "ZeroKit", condition: .when(platforms: [.macOS])),
                .product(name: "ZeroKitTestKit", package: "ZeroKit")
            ],
            path: "Tests/SuperspaceCoreTests"
        )
    ],
    swiftLanguageModes: [.v5]
)
