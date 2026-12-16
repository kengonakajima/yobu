// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "yobu",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(
            name: "yobu",
            path: "Sources/yobu",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
