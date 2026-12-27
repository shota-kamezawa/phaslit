import AppKit
import Foundation
import PhaslitApplication
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitFilePlayback
import PhaslitInputMonitor
import PhaslitLiveCapture
import SwiftUI
import Testing

@testable import PhaslitApp

@Suite("UI Catalog Generator Tests", .serialized)
@MainActor
struct UICatalogGeneratorTests {
    nonisolated private static let outputDirectoryEnvKey = "PHASLIT_UI_CATALOG_OUTPUT_DIR"

    private static let defaultMainWindowSize = CGSize(
        width: MainWindowLayoutMetrics.defaultWidth,
        height: MainWindowLayoutMetrics.defaultHeight
    )
    private static let narrowSingleColumnSize = CGSize(
        width: DesignTokens.Layout.minWidth,
        height: DesignTokens.Layout.minHeight
    )
    private static let settingsWindowSize = CGSize(width: 520, height: 340)

    private enum CatalogSceneID: String, CaseIterable {
        case liveActiveDSP = "live-active-dsp"
        case liveStoppedDSP = "live-stopped-dsp"
        case liveBypassDSP = "live-bypass-dsp"
        case liveCurve1D = "live-curve-1d"
        case livePermissionDenied = "live-permission-denied"
        case liveNoticeOverlay = "live-notice-overlay"
        case liveErrorOverlay = "live-error-overlay"
        case fileIdle = "file-idle"
        case filePlayingSpeed = "file-playing-speed"
        case filePausedABLoop = "file-paused-ab-loop"
        case inputMonitorTab = "input-monitor-tab"
        case narrowSingleColumn = "narrow-single-column"
        case settingsGeneral = "settings-general"
        case settingsAudio = "settings-audio"

        @MainActor
        var renderSize: CGSize {
            switch self {
            case .narrowSingleColumn:
                return UICatalogGeneratorTests.narrowSingleColumnSize
            case .settingsGeneral, .settingsAudio:
                return UICatalogGeneratorTests.settingsWindowSize
            default:
                return UICatalogGeneratorTests.defaultMainWindowSize
            }
        }
    }

    private enum CatalogAppearance: String, CaseIterable {
        case light
        case dark

        var nsAppearanceName: NSAppearance.Name {
            switch self {
            case .light:
                return .aqua
            case .dark:
                return .darkAqua
            }
        }
    }

    nonisolated private static var isCatalogGenerationEnabled: Bool {
        let value = ProcessInfo.processInfo.environment[outputDirectoryEnvKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value != nil && !(value?.isEmpty ?? true)
    }

    @Test(
        "Renders deterministic offscreen UI catalog PNGs across all 14 scenes in Light and Dark",
        .enabled(if: Self.isCatalogGenerationEnabled)
    )
    func generateVisualCatalog() async throws {
        let rawOutputDirPath = try #require(
            ProcessInfo.processInfo.environment[Self.outputDirectoryEnvKey]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            "\(Self.outputDirectoryEnvKey) must be set when UI catalog generation is enabled"
        )
        let outputDirectoryURL = URL(fileURLWithPath: rawOutputDirPath, isDirectory: true)
        try FileManager.default.createDirectory(at: outputDirectoryURL, withIntermediateDirectories: true)

        for scene in CatalogSceneID.allCases {
            for appearance in CatalogAppearance.allCases {
                let fileName = "\(scene.rawValue)-\(appearance.rawValue).png"
                let pngData = try await renderCatalogScene(scene, appearance: appearance)
                OffscreenTestFixtures.assertValidPNG(
                    pngData,
                    expectedSize: scene.renderSize,
                    minimumDistinctColors: 8,
                    sceneName: fileName
                )

                let destination = outputDirectoryURL.appendingPathComponent(fileName)
                try pngData.write(to: destination, options: .atomic)
            }
        }
    }

    // MARK: - Scene Rendering

    private func renderCatalogScene(
        _ scene: CatalogSceneID,
        appearance: CatalogAppearance
    ) async throws -> Data {
        switch scene {
        case .settingsGeneral:
            return try renderSettingsScene(tab: .general, size: scene.renderSize, appearance: appearance)
        case .settingsAudio:
            return try renderSettingsScene(tab: .audio, size: scene.renderSize, appearance: appearance)
        default:
            return try await renderMainWindowScene(scene, appearance: appearance)
        }
    }

    private func renderSettingsScene(
        tab: SettingsTab,
        size: CGSize,
        appearance: CatalogAppearance
    ) throws -> Data {
        let builtInSpeakers = OffscreenTestFixtures.builtInSpeakers
        let studioHeadphones = OffscreenTestFixtures.studioHeadphones
        let outputCatalog = OffscreenMockOutputDeviceCatalog(
            devices: [builtInSpeakers, studioHeadphones],
            defaultDevice: builtInSpeakers
        )
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: OffscreenMockLiveBackend()),
            fileEngine: AudioFilePlaybackEngine(backend: OffscreenMockFileBackend()),
            parameterStore: SpatialParameterStore(),
            settingsStore: InMemorySettingsStore(),
            restorePersistedParameters: false,
            processFetcher: { OffscreenTestFixtures.sampleProcesses },
            observerStarter: { _ in {} },
            permissionChecker: OffscreenMockPermissionChecker(status: .granted),
            outputDeviceCatalog: outputCatalog
        )
        defer { viewModel.shutdown() }

        viewModel.isMenuBarResidentEnabled = true
        viewModel.hideDockIconWhenWindowClosed = true
        viewModel.selectOutputDevice(.device(uid: studioHeadphones.uid))

        let rootView: AnyView
        let windowTitle: String
        switch tab {
        case .general:
            rootView = AnyView(SettingsGeneralTabView(viewModel: viewModel))
            windowTitle = "Phaslit 設定 — 一般"
        case .audio:
            rootView = AnyView(SettingsAudioTabView(viewModel: viewModel))
            windowTitle = "Phaslit 設定 — オーディオ"
        }

        let host = OffscreenRenderHost(
            rootView: rootView,
            appearanceName: appearance.nsAppearanceName,
            size: size,
            windowTitle: windowTitle
        )
        defer { host.tearDown() }
        host.pumpRunLoop(for: 0.12)
        return try host.capturePNG()
    }

    private func renderMainWindowScene(
        _ scene: CatalogSceneID,
        appearance: CatalogAppearance
    ) async throws -> Data {
        let buffer = SpatialSpectrumBuffer()
        let store = SpatialParameterStore()

        let permissionStatus: AudioCapturePermissionStatus =
            scene == .livePermissionDenied ? .denied : .granted

        let liveBackend = OffscreenMockLiveBackend()
        let fileBackend = OffscreenMockFileBackend()

        let builtInSpeakers = OffscreenTestFixtures.builtInSpeakers
        let studioHeadphones = OffscreenTestFixtures.studioHeadphones
        let outputCatalog = OffscreenMockOutputDeviceCatalog(
            devices: [builtInSpeakers, studioHeadphones],
            defaultDevice: builtInSpeakers
        )

        let monitorEngine = InputMonitorAudioEngine(
            backend: OffscreenMockMonitorBackend(outputDevice: builtInSpeakers),
            permissionChecker: OffscreenMockMicPermissionChecker(status: .authorized),
            deviceCatalog: OffscreenMockInputDeviceCatalog(
                devices: [OffscreenTestFixtures.builtInMic, OffscreenTestFixtures.usbInterfaceInput],
                defaultDevice: OffscreenTestFixtures.builtInMic
            ),
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0
        )
        let inputMonitor = InputMonitorViewModel(
            engine: monitorEngine,
            deviceObserverFactory: NoOpAudioInputDeviceObserverFactory(),
            outputDeviceProvider: { builtInSpeakers }
        )

        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend),
            parameterStore: store,
            spectrumBuffer: buffer,
            settingsStore: InMemorySettingsStore(),
            restorePersistedParameters: false,
            processFetcher: { OffscreenTestFixtures.sampleProcesses },
            observerStarter: { _ in {} },
            permissionChecker: OffscreenMockPermissionChecker(status: permissionStatus),
            outputDeviceCatalog: outputCatalog,
            inputMonitor: inputMonitor
        )
        defer { viewModel.shutdown() }

        let uiState = MainWindowUIState()
        inputMonitor.refreshInputDevices()
        await configureViewModel(viewModel, uiState: uiState, for: scene)

        let rootView: AnyView
        switch scene {
        case .liveNoticeOverlay:
            rootView = AnyView(
                ContentView(viewModel: viewModel, uiState: uiState)
                    .overlay(alignment: .bottomTrailing) {
                        FloatingNoticeOverlay(
                            statusNotice: "選択していた出力先が利用できなくなったため、「Studio Headphones」へ切り替えました。"
                        )
                        .padding(.trailing, DesignTokens.Spacing.md)
                        .padding(.bottom, DesignTokens.Layout.footerHeight + DesignTokens.Spacing.md)
                    }
            )
        case .liveErrorOverlay:
            rootView = AnyView(
                ContentView(viewModel: viewModel, uiState: uiState)
                    .overlay(alignment: .bottomTrailing) {
                        FloatingNoticeOverlay(
                            statusNotice: "出力先を「Studio Headphones」へ切り替えました。",
                            errorMessage: "オーディオセッションの開始に失敗しました。",
                            errorRecoverySuggestion: "出力デバイスの接続状態を確認して再試行してください。"
                        )
                        .padding(.trailing, DesignTokens.Spacing.md)
                        .padding(.bottom, DesignTokens.Layout.footerHeight + DesignTokens.Spacing.md)
                    }
            )
        default:
            rootView = AnyView(ContentView(viewModel: viewModel, uiState: uiState))
        }

        let host = OffscreenRenderHost(
            rootView: rootView,
            appearanceName: appearance.nsAppearanceName,
            size: scene.renderSize
        )
        defer { host.tearDown() }

        let shouldRenderSpectrum =
            scene != .liveStoppedDSP && scene != .fileIdle && scene != .livePermissionDenied
            && scene != .liveErrorOverlay
        if shouldRenderSpectrum {
            OffscreenTestFixtures.publishSyntheticStereoSpectrum(to: buffer)
        }
        viewModel.setWindowVisible(true)
        viewModel.setVisualizationAttached(true)
        viewModel.spectrumRenderCache.pullLatest(from: buffer, at: Date())
        viewModel.pollLatencyMetrics()

        host.pumpRunLoop(for: 0.2)

        if scene == .inputMonitorTab {
            viewModel.inputMonitor.pollLevelSnapshot()
            viewModel.inputMonitor.pollLatencyMetrics()
        }

        if scene == .filePlayingSpeed {
            viewModel.setPlaybackRate(0.80)
            host.pumpRunLoop(for: 0.04)
            viewModel.setPlaybackRate(0.75)
            host.pumpRunLoop(for: 0.08)
        }

        if shouldRenderSpectrum {
            OffscreenTestFixtures.publishSyntheticStereoSpectrum(to: buffer)
            viewModel.spectrumRenderCache.pullLatest(from: buffer, at: Date())
        }

        return try host.capturePNG()
    }

    private func configureViewModel(
        _ viewModel: PhaslitViewModel,
        uiState: MainWindowUIState,
        for scene: CatalogSceneID
    ) async {
        viewModel.refreshProcesses()
        viewModel.visualizationMode = .map2D
        viewModel.isMenuBarResidentEnabled = true
        viewModel.hideDockIconWhenWindowClosed = false
        uiState.selectedInspectorTab = .spatialDSP
        viewModel.filePlaybackUIState.selectedTab = .speedAndKey

        switch scene {
        case .liveActiveDSP:
            viewModel.selectInputMode(.liveCapture)
            viewModel.selectSource(optionID: viewModel.systemAudioSourceOption.id)
            _ = viewModel.applyPreset(id: "builtin.vocal-isolate")
            viewModel.start()

        case .liveStoppedDSP:
            viewModel.selectInputMode(.liveCapture)
            viewModel.selectSource(optionID: viewModel.systemAudioSourceOption.id)

        case .liveBypassDSP:
            viewModel.selectInputMode(.liveCapture)
            viewModel.selectSource(optionID: viewModel.systemAudioSourceOption.id)
            _ = viewModel.applyPreset(id: "builtin.vocal-isolate")
            viewModel.start()
            viewModel.bypass = true

        case .liveCurve1D:
            viewModel.selectInputMode(.liveCapture)
            viewModel.selectSource(optionID: viewModel.systemAudioSourceOption.id)
            _ = viewModel.applyPreset(id: "builtin.vocal-isolate")
            viewModel.visualizationMode = .curve1D
            viewModel.start()

        case .livePermissionDenied:
            viewModel.selectInputMode(.liveCapture)
            viewModel.handleApplicationDidBecomeActive()

        case .liveNoticeOverlay:
            viewModel.selectInputMode(.liveCapture)
            viewModel.selectSource(optionID: viewModel.systemAudioSourceOption.id)
            _ = viewModel.applyPreset(id: "builtin.vocal-isolate")
            viewModel.start()

        case .liveErrorOverlay:
            viewModel.selectInputMode(.liveCapture)
            viewModel.selectSource(optionID: viewModel.systemAudioSourceOption.id)

        case .fileIdle:
            viewModel.selectInputMode(.filePlayback)

        case .filePlayingSpeed:
            viewModel.selectInputMode(.filePlayback)
            _ = viewModel.applyPreset(id: "builtin.left-guitar")
            viewModel.loadAudioFile(at: URL(fileURLWithPath: "/tmp/Demo_Session_Mix_48kHz.wav"))
            viewModel.playFile()
            viewModel.seekFile(to: 58.0)
            viewModel.setPlaybackRate(0.75)
            viewModel.setLoopPointA(at: 48.0)
            viewModel.setLoopPointB(at: 72.5)
            viewModel.setLoopEnabled(true)
            viewModel.filePlaybackUIState.selectedTab = .speedAndKey

        case .filePausedABLoop:
            viewModel.selectInputMode(.filePlayback)
            _ = viewModel.applyPreset(id: "builtin.left-guitar")
            viewModel.loadAudioFile(at: URL(fileURLWithPath: "/tmp/Demo_Session_Mix_48kHz.wav"))
            viewModel.playFile()
            viewModel.seekFile(to: 64.0)
            viewModel.setLoopPointA(at: 48.0)
            viewModel.setLoopPointB(at: 72.5)
            viewModel.setLoopEnabled(true)
            viewModel.pauseFile()
            viewModel.filePlaybackUIState.selectedTab = .abLoop

        case .inputMonitorTab:
            viewModel.selectInputMode(.liveCapture)
            viewModel.selectSource(optionID: viewModel.systemAudioSourceOption.id)
            uiState.selectedInspectorTab = .inputMonitor
            await viewModel.inputMonitor.startMonitoringAsync()
            #expect(viewModel.inputMonitor.isRunning)
            viewModel.inputMonitor.pollLevelSnapshot()
            viewModel.inputMonitor.pollLatencyMetrics()

        case .narrowSingleColumn:
            viewModel.selectInputMode(.liveCapture)
            viewModel.selectSource(optionID: viewModel.systemAudioSourceOption.id)
            _ = viewModel.applyPreset(id: "builtin.vocal-isolate")
            viewModel.start()

        case .settingsGeneral, .settingsAudio:
            break
        }
    }
}
