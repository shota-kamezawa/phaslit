// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Phaslit",
    defaultLocalization: "en",
    platforms: [
        .macOS("14.2")
    ],
    products: [
        .executable(name: "PhaslitApp", targets: ["PhaslitApp"]),
        .executable(name: "phaslit-analyze", targets: ["PhaslitBenchmark"]),
        .library(name: "PhaslitDSP", targets: ["PhaslitDSP"]),
    ],
    targets: [
        // MARK: - Core Layer
        .target(
            name: "CPhaslitAtomics",
            path: "Sources/Core/CPhaslitAtomics"
        ),
        .target(
            name: "PhaslitDSP",
            dependencies: ["CPhaslitAtomics"],
            path: "Sources/Core/PhaslitDSP"
        ),
        .target(
            name: "PhaslitLocalization",
            path: "Sources/Core/PhaslitLocalization",
            resources: [
                .process("Resources")
            ]
        ),

        // MARK: - Audio Layer
        .target(
            name: "PhaslitCoreAudioHAL",
            dependencies: ["CPhaslitAtomics", "PhaslitLocalization"],
            path: "Sources/Audio/PhaslitCoreAudioHAL"
        ),
        .target(
            name: "PhaslitLiveCapture",
            dependencies: ["CPhaslitAtomics", "PhaslitDSP", "PhaslitCoreAudioHAL", "PhaslitLocalization"],
            path: "Sources/Audio/PhaslitLiveCapture"
        ),
        .target(
            name: "PhaslitFilePlayback",
            dependencies: ["CPhaslitAtomics", "PhaslitDSP", "PhaslitCoreAudioHAL", "PhaslitLocalization"],
            path: "Sources/Audio/PhaslitFilePlayback"
        ),
        .target(
            name: "PhaslitInputMonitor",
            dependencies: ["CPhaslitAtomics", "PhaslitCoreAudioHAL", "PhaslitLocalization"],
            path: "Sources/Audio/PhaslitInputMonitor"
        ),

        // MARK: - Application Layer
        .target(
            name: "PhaslitApplication",
            dependencies: [
                "PhaslitDSP",
                "PhaslitLocalization",
                "PhaslitCoreAudioHAL",
                "PhaslitLiveCapture",
                "PhaslitFilePlayback",
                "PhaslitInputMonitor",
            ],
            path: "Sources/Application/PhaslitApplication"
        ),

        // MARK: - Presentation Layer
        .executableTarget(
            name: "PhaslitApp",
            dependencies: ["PhaslitApplication", "PhaslitDSP", "PhaslitLocalization"],
            path: "Sources/Presentation/PhaslitApp"
        ),
        .executableTarget(
            name: "PhaslitBenchmark",
            dependencies: ["PhaslitDSP"],
            path: "Sources/Presentation/PhaslitBenchmark"
        ),

        // MARK: - Tests
        .target(
            name: "CPhaslitAllocationTracker",
            path: "Tests/CPhaslitAllocationTracker"
        ),
        .target(
            name: "PhaslitAllocationTracker",
            dependencies: ["CPhaslitAllocationTracker"],
            path: "Tests/PhaslitAllocationTracker"
        ),
        .target(
            name: "PhaslitITFTestSupport",
            path: "Tests/PhaslitITFTestSupport"
        ),
        .target(
            name: "PhaslitConcurrencyTestSupport",
            path: "Tests/PhaslitConcurrencyTestSupport"
        ),
        .testTarget(
            name: "PhaslitConcurrencyTestSupportTests",
            dependencies: ["PhaslitConcurrencyTestSupport"]
        ),
        .testTarget(
            name: "PhaslitDSPTests",
            dependencies: ["PhaslitDSP", "PhaslitAllocationTracker", "PhaslitConcurrencyTestSupport"]
        ),
        .testTarget(
            name: "PhaslitLocalizationTests",
            dependencies: ["PhaslitLocalization", "PhaslitConcurrencyTestSupport"]
        ),
        .testTarget(
            name: "PhaslitCoreAudioHALTests",
            dependencies: ["PhaslitCoreAudioHAL", "PhaslitDSP", "PhaslitLocalization"]
        ),
        .testTarget(
            name: "PhaslitLiveCaptureTests",
            dependencies: [
                "PhaslitLiveCapture",
                "PhaslitCoreAudioHAL",
                "PhaslitDSP",
                "PhaslitLocalization",
                "CPhaslitAtomics",
                "PhaslitAllocationTracker",
                "PhaslitITFTestSupport",
                "PhaslitConcurrencyTestSupport",
            ]
        ),
        .testTarget(
            name: "PhaslitFilePlaybackTests",
            dependencies: [
                "PhaslitFilePlayback",
                "PhaslitCoreAudioHAL",
                "PhaslitDSP",
                "PhaslitLocalization",
                "PhaslitAllocationTracker",
            ]
        ),
        .testTarget(
            name: "PhaslitInputMonitorTests",
            dependencies: [
                "PhaslitInputMonitor",
                "PhaslitCoreAudioHAL",
                "PhaslitLocalization",
                "CPhaslitAtomics",
                "PhaslitAllocationTracker",
            ]
        ),
        .testTarget(
            name: "PhaslitApplicationTests",
            dependencies: [
                "PhaslitApplication",
                "PhaslitCoreAudioHAL",
                "PhaslitLiveCapture",
                "PhaslitFilePlayback",
                "PhaslitInputMonitor",
                "PhaslitDSP",
                "PhaslitLocalization",
                "PhaslitITFTestSupport",
                "PhaslitConcurrencyTestSupport",
            ]
        ),
        .testTarget(
            name: "PhaslitAppTests",
            dependencies: [
                "PhaslitApp",
                "PhaslitApplication",
                "PhaslitCoreAudioHAL",
                "PhaslitLiveCapture",
                "PhaslitFilePlayback",
                "PhaslitInputMonitor",
                "PhaslitDSP",
                "PhaslitLocalization",
            ]
        ),
        .testTarget(
            name: "PhaslitBenchmarkTests",
            dependencies: ["PhaslitBenchmark", "PhaslitDSP"]
        ),
    ]
)
