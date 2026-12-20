// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacAssistant",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "MacAssistant", targets: ["MacAssistant"])],
    targets: [
        .executableTarget(name: "MacAssistant"),
        .testTarget(name: "MacAssistantTests", dependencies: ["MacAssistant"]),
    ],
    swiftLanguageModes: [.v5]
)
