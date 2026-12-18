// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "StateGuardSwift",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "StateGuardCore", targets: ["StateGuardCore"]),
        .executable(name: "StateGuardSwift", targets: ["StateGuardSwift"])
    ],
    targets: [
        .target(
            name: "StateGuardCore"
        ),
        .executableTarget(
            name: "StateGuardSwift",
            dependencies: ["StateGuardCore"]
        ),
        .testTarget(
            name: "StateGuardSwiftTests",
            dependencies: ["StateGuardCore"]
        )
    ]
)
