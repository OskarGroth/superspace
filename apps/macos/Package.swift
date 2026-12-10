// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "SuperspaceMetal",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "superspace-metal", targets: ["SuperspaceMetal"])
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
        .executableTarget(
            name: "SuperspaceMetal",
            dependencies: ["CMachIOSurface"],
            path: "Sources/SuperspaceMetal",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("CoreText"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("IOSurface"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("ImageIO"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        )
    ]
)
