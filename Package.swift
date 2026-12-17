// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Screencast",
    platforms: [.macOS("15.4")],
    targets: [
        .executableTarget(
            name: "Screencast",
            path: "Sources/Screencast"
        )
    ],
    swiftLanguageModes: [.v5]
)
