// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "SilentDictation",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "SilentDictation", resources: [.copy("Resources/conomo_timing.py")]),
        .testTarget(name: "SilentDictationTests", dependencies: ["SilentDictation"])
    ]
)
