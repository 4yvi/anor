// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "DBClient",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "DBClient", targets: ["DBClient"]),
        .library(name: "DBCore", targets: ["DBCore"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.80.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.29.0")
    ],
    targets: [
        // Drivers, models and export. No UI, fully unit-tested.
        .target(name: "DBCore", dependencies: [
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOSSL", package: "swift-nio-ssl")
        ]),
        .executableTarget(name: "DBClient", dependencies: ["DBCore"]),
        .testTarget(name: "DBCoreTests", dependencies: ["DBCore"])
    ]
)
