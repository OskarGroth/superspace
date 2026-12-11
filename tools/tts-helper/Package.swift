// swift-tools-version: 6.3
import PackageDescription

let package = Package(
    name: "SuperspaceTTSHelper",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "superspace-tts-helper", targets: ["superspace-tts-helper"])
    ],
    dependencies: [
        .package(
            url: "https://github.com/Blaizzy/mlx-audio-swift.git",
            revision: "ea001a1087a813abd1d73d7267fb9f807bddb319"
        )
    ],
    targets: [
        .executableTarget(
            name: "superspace-tts-helper",
            dependencies: [
                .product(name: "MLXAudioCore", package: "mlx-audio-swift"),
                .product(name: "MLXAudioTTS", package: "mlx-audio-swift")
            ],
            path: "Sources"
        )
    ]
)
