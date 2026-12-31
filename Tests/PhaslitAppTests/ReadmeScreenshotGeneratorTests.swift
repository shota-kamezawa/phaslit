import AppKit
import Foundation
import PhaslitApplication
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitFilePlayback
import PhaslitInputMonitor
import PhaslitLiveCapture
import PhaslitLocalization
import SwiftUI
import Testing

@testable import PhaslitApp

@Suite("README Screenshot Generator Tests", .serialized)
@MainActor
struct ReadmeScreenshotGeneratorTests {
    nonisolated private static let outputDirectoryEnvKey = "PHASLIT_SCREENSHOT_OUTPUT_DIR"
    private static let renderSize = CGSize(
        width: MainWindowLayoutMetrics.defaultWidth,
        height: MainWindowLayoutMetrics.defaultHeight
    )

    private struct ScreenshotScene {
        enum Mode {
            case liveCapture
            case filePlayback
        }

        let fileName: String
        let mode: Mode
        let appearanceName: NSAppearance.Name
    }

    private static let allScenes: [ScreenshotScene] = [
        ScreenshotScene(
            fileName: "phaslit-main-dark.png",
            mode: .liveCapture,
            appearanceName: .darkAqua
        ),
        ScreenshotScene(
            fileName: "phaslit-main-light.png",
            mode: .liveCapture,
            appearanceName: .aqua
        ),
        ScreenshotScene(
            fileName: "phaslit-file-playback-dark.png",
            mode: .filePlayback,
            appearanceName: .darkAqua
        ),
        ScreenshotScene(
            fileName: "phaslit-file-playback-light.png",
            mode: .filePlayback,
            appearanceName: .aqua
        ),
    ]

    nonisolated private static var isScreenshotGenerationEnabled: Bool {
        let value = ProcessInfo.processInfo.environment[outputDirectoryEnvKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value != nil && !(value?.isEmpty ?? true)
    }

    @Test(
        "Renders deterministic offscreen ContentView PNGs for every supported locale and exports when output directory is set",
        .enabled(if: Self.isScreenshotGenerationEnabled)
    )
    func generateAndVerifyScreenshots() throws {
        let rawOutputDirPath = try #require(
            ProcessInfo.processInfo.environment[Self.outputDirectoryEnvKey]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            "\(Self.outputDirectoryEnvKey) must be set when screenshot generation is enabled"
        )
        let outputDirectoryURL = URL(fileURLWithPath: rawOutputDirPath, isDirectory: true)
        try FileManager.default.createDirectory(at: outputDirectoryURL, withIntermediateDirectories: true)

        for language in PhaslitLanguage.allCases {
            let localeDirectoryURL = outputDirectoryURL.appendingPathComponent(language.rawValue, isDirectory: true)
            try FileManager.default.createDirectory(at: localeDirectoryURL, withIntermediateDirectories: true)

            try PhaslitL10n.withLanguage(language) {
                for scene in Self.allScenes {
                    let pngData = try renderScene(scene, language: language)
                    OffscreenTestFixtures.assertValidPNG(
                        pngData,
                        expectedSize: Self.renderSize,
                        sceneName: "\(language.rawValue)/\(scene.fileName)"
                    )

                    let destination = localeDirectoryURL.appendingPathComponent(scene.fileName)
                    try pngData.write(to: destination, options: .atomic)
                }
            }
        }
    }

    // MARK: - Scene Rendering

    private func renderScene(_ scene: ScreenshotScene, language: PhaslitLanguage) throws -> Data {
        let buffer = SpatialSpectrumBuffer()
        let store = SpatialParameterStore()
        let liveBackend = OffscreenMockLiveBackend()
        let fileBackend = OffscreenMockFileBackend()

        let builtInSpeakers = OffscreenTestFixtures.builtInSpeakers(for: language)
        let studioHeadphones = OffscreenTestFixtures.studioHeadphones
        let builtInMic = OffscreenTestFixtures.builtInMic(for: language)
        let outputCatalog = OffscreenMockOutputDeviceCatalog(
            devices: [builtInSpeakers, studioHeadphones],
            defaultDevice: builtInSpeakers
        )
        let monitorEngine = InputMonitorAudioEngine(
            backend: OffscreenMockMonitorBackend(outputDevice: builtInSpeakers),
            permissionChecker: OffscreenMockMicPermissionChecker(status: .authorized),
            deviceCatalog: OffscreenMockInputDeviceCatalog(
                devices: [OffscreenTestFixtures.usbInterfaceInput, builtInMic],
                defaultDevice: OffscreenTestFixtures.usbInterfaceInput
            ),
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0
        )
        let inputMonitor = InputMonitorViewModel(
            engine: monitorEngine,
            deviceObserverFactory: NoOpAudioInputDeviceObserverFactory(),
            outputDeviceProvider: { builtInSpeakers }
        )
        inputMonitor.refreshInputDevices()
        inputMonitor.selectInputDevice(uid: OffscreenTestFixtures.usbInterfaceInput.uid)

        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend),
            parameterStore: store,
            spectrumBuffer: buffer,
            settingsStore: InMemorySettingsStore(),
            restorePersistedParameters: false,
            processFetcher: { OffscreenTestFixtures.sampleProcesses },
            observerStarter: { _ in {} },
            permissionChecker: OffscreenMockPermissionChecker(),
            outputDeviceCatalog: outputCatalog,
            inputMonitor: inputMonitor
        )
        defer {
            viewModel.shutdown()
        }

        configureViewModel(viewModel, for: scene.mode)

        let host = OffscreenRenderHost(
            rootView: ContentView(viewModel: viewModel),
            appearanceName: scene.appearanceName,
            size: Self.renderSize
        )
        defer {
            host.tearDown()
        }

        OffscreenTestFixtures.publishSyntheticStereoSpectrum(to: buffer)
        viewModel.setWindowVisible(true)
        viewModel.setVisualizationAttached(true)
        viewModel.spectrumRenderCache.pullLatest(from: buffer, at: Date())
        viewModel.pollLatencyMetrics()

        host.pumpRunLoop(for: 0.25)

        if scene.mode == .filePlayback {
            // Re-apply playback rate after initial NSHostingView layout so stepped NSSlider syncs thumb position.
            viewModel.setPlaybackRate(0.80)
            host.pumpRunLoop(for: 0.05)
            viewModel.setPlaybackRate(0.75)
            host.pumpRunLoop(for: 0.1)
        }

        OffscreenTestFixtures.publishSyntheticStereoSpectrum(to: buffer)
        viewModel.spectrumRenderCache.pullLatest(from: buffer, at: Date())

        return try host.capturePNG()
    }

    private func configureViewModel(_ viewModel: PhaslitViewModel, for mode: ScreenshotScene.Mode) {
        viewModel.refreshProcesses()
        viewModel.visualizationMode = .map2D
        viewModel.isMenuBarResidentEnabled = true
        viewModel.hideDockIconWhenWindowClosed = false

        switch mode {
        case .liveCapture:
            viewModel.selectInputMode(.liveCapture)
            viewModel.selectSource(optionID: viewModel.systemAudioSourceOption.id)
            _ = viewModel.applyPreset(id: "builtin.vocal-isolate")
            viewModel.start()

        case .filePlayback:
            viewModel.selectInputMode(.filePlayback)
            _ = viewModel.applyPreset(id: "builtin.left-guitar")
            viewModel.loadAudioFile(at: URL(fileURLWithPath: "/tmp/Demo_Session_Mix_48kHz.wav"))
            viewModel.playFile()
            viewModel.seekFile(to: 58.0)
            viewModel.setPlaybackRate(0.75)
            viewModel.setLoopPointA(at: 48.0)
            viewModel.setLoopPointB(at: 72.5)
            viewModel.setLoopEnabled(true)
        }
    }
}
