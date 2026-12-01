// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Duika",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Duika", targets: ["Duika"])],
    targets: [
        .target(name: "HeaterCore"),
        .executableTarget(name: "Duika", dependencies: ["HeaterCore"]),
        .testTarget(name: "HeaterCoreTests", dependencies: ["HeaterCore"]),
        .testTarget(name: "DuikaTests", dependencies: ["Duika", "HeaterCore"]),
    ]
)
