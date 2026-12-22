// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "DBClient",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "DBClient", targets: ["DBClient"]),
        .library(name: "DBCore", targets: ["DBCore"])
    ],
    targets: [
        // Drivers, models and export. No UI, fully unit-tested.
        .target(name: "DBCore"),
        .executableTarget(name: "DBClient", dependencies: ["DBCore"]),
        .testTarget(name: "DBCoreTests", dependencies: ["DBCore"])
    ]
)
