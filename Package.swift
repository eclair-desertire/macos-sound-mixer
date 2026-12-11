// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SoundMixer",
    platforms: [.macOS("14.2")],
    targets: [
        .executableTarget(
            name: "SoundMixer",
            path: "Sources/SoundMixer"
        )
    ],
    swiftLanguageModes: [.v5]
)
