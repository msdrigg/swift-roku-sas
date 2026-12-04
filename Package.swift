// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "swift-roku-sas",
    platforms: [.macOS(.v13), .iOS(.v16), .tvOS(.v16), .watchOS(.v9), .visionOS(.v1)],
    products: [
        .library(name: "RokuSAS", targets: ["RokuSAS"]),
    ],
    dependencies: [
        .package(url: "https://github.com/alta/swift-opus", from: "0.0.2"),
    ],
    targets: [
        .target(
            name: "RokuSAS",
            dependencies: [.product(name: "Copus", package: "swift-opus")]
        ),
        .testTarget(
            name: "RokuSASTests",
            dependencies: ["RokuSAS"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
