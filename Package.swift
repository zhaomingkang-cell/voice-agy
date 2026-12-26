// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "voice-agy",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "VoiceAgy", targets: ["VoiceAgyApp"])
    ],
    targets: [
        .target(
            name: "VoiceAgyCore"
        ),
        .executableTarget(
            name: "VoiceAgyApp",
            dependencies: ["VoiceAgyCore"]
        ),
        .testTarget(
            name: "VoiceAgyCoreTests",
            dependencies: ["VoiceAgyCore"]
        )
    ]
)
