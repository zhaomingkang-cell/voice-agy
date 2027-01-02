// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "voice-agy",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "VoiceAgy", targets: ["VoiceAgyApp"]),
        .executable(name: "VoiceAgyCLI", targets: ["VoiceAgyCLI"])
    ],
    targets: [
        .target(
            name: "VoiceAgyHookCore"
        ),
        .target(
            name: "VoiceAgyCore",
            dependencies: ["VoiceAgyHookCore"]
        ),
        .executableTarget(
            name: "VoiceAgyCLI",
            dependencies: ["VoiceAgyHookCore"]
        ),
        .executableTarget(
            name: "VoiceAgyApp",
            dependencies: ["VoiceAgyCore"]
        ),
        .executableTarget(
            name: "VoiceAgyBench",
            dependencies: ["VoiceAgyCore"]
        ),
        .testTarget(
            name: "VoiceAgyCoreTests",
            dependencies: ["VoiceAgyCore"]
        )
    ]
)
