// swift-tools-version:5.9
// Vendored copy of alexeichhorn/YouTubeKit (MIT, see LICENSE), renamed to StreamKit
// so it can live next to b5i/YouTubeKit, which uses the same module name.
import PackageDescription

let package = Package(
    name: "StreamKit",
    platforms: [.iOS(.v16)],
    products: [
        .library(name: "StreamKit", targets: ["StreamKit"]),
    ],
    targets: [
        .target(
            name: "StreamKit",
            dependencies: [],
            resources: [.process("Resources")]
        ),
    ]
)
