// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Phaslit",
    platforms: [
        .macOS("14.2")
    ],
    products: [
        .executable(name: "PhaslitApp", targets: ["PhaslitApp"]),
        .library(name: "PhaslitAudio", targets: ["PhaslitAudio"]),
        .library(name: "PhaslitDSP", targets: ["PhaslitDSP"]),
    ],
    targets: [
        .target(
            name: "CPhaslitAtomics"
        ),
        .target(
            name: "PhaslitDSP",
            dependencies: ["CPhaslitAtomics"]
        ),
        .target(
            name: "PhaslitAudio",
            dependencies: ["CPhaslitAtomics", "PhaslitDSP"]
        ),
        .executableTarget(
            name: "PhaslitApp",
            dependencies: ["PhaslitAudio", "PhaslitDSP"]
        ),
        .testTarget(
            name: "PhaslitDSPTests",
            dependencies: ["PhaslitDSP"]
        ),
        .testTarget(
            name: "PhaslitAudioTests",
            dependencies: ["PhaslitAudio", "PhaslitDSP"]
        ),
        .testTarget(
            name: "PhaslitAppTests",
            dependencies: ["PhaslitApp", "PhaslitAudio", "PhaslitDSP"]
        ),
    ]
)
