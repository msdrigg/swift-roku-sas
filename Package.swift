// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "swift-roku-sas",
    platforms: [.macOS(.v13), .iOS(.v16), .tvOS(.v16), .watchOS(.v9), .visionOS(.v1)],
    products: [
        .library(name: "RokuSAS", targets: ["RokuSAS"]),
    ],
    targets: [
        .target(
            name: "RokuSAS"
        ),
        .testTarget(
            name: "RokuSASTests",
            dependencies: ["RokuSAS"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
