// swift-tools-version:5.10
// Root manifest of the public ArrowMic repo, so the ArrowMicKit package can be added
// by the repo URL and listed on the Swift Package Index. The same package is also
// described in ArrowMicKit/Package.swift for work inside that folder.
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
            path: "ArrowMicKit/Sources/ArrowMicKit",
            resources: [.copy("Resources/silero_vad.mlmodelc")]
        ),
        .testTarget(
            name: "ArrowMicKitTests",
            dependencies: ["ArrowMicKit"],
            path: "ArrowMicKit/Tests/ArrowMicKitTests"
        ),
    ]
)
