// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "AGVoice",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "AGVoiceCore", targets: ["AGVoiceCore"]),
        .executable(name: "AGVoice", targets: ["AGVoiceApp"])
    ],
    targets: [
        .target(
            name: "AGVoiceCore",
            path: "Sources/AGVoiceCore"
        ),
        .executableTarget(
            name: "AGVoiceApp",
            dependencies: ["AGVoiceCore"],
            path: "Sources/AGVoiceApp"
        ),
        .testTarget(
            name: "AGVoiceCoreTests",
            dependencies: ["AGVoiceCore"],
            path: "Tests/AGVoiceCoreTests"
        )
    ]
)
