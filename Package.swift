// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ZYSubPlayer",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "ZYSubPlayer", targets: ["ZYSubPlayer"])
    ],
    targets: [
        .executableTarget(
            name: "ZYSubPlayer",
            path: "Sources/ZYSubPlayer",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
