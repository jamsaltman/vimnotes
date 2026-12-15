// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Vimnotes",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Vimnotes", targets: ["Vimnotes"])],
    targets: [
        .executableTarget(name: "Vimnotes", resources: [.copy("Resources/desk.lua"), .copy("Resources/NightService.png")]),
        .testTarget(name: "VimnotesTests", dependencies: ["Vimnotes"])
    ]
)
