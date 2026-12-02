// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "ArrowMicKit",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [
        .library(name: "ArrowMicKit", targets: ["ArrowMicKit"]),
    ],
    targets: [
        .target(
            name: "ArrowMicKit",
            resources: [.copy("Resources/silero_vad.mlmodelc")]
        ),
        .testTarget(name: "ArrowMicKitTests", dependencies: ["ArrowMicKit"]),
    ]
)
