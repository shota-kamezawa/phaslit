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
            return try renderStaticView(
                CatalogSettingsGeneralPreview(),
                size: scene.renderSize,
                appearance: appearance,
                windowTitle: "Phaslit 設定 — 一般"
            )
        case .settingsAudio:
            return try renderStaticView(
                CatalogSettingsAudioPreview(),
                size: scene.renderSize,
                appearance: appearance,
                windowTitle: "Phaslit 設定 — オーディオ"
            )
        default:
            return try await renderMainWindowScene(scene, appearance: appearance)
        }
    }

    private func renderStaticView<Content: View>(
        _ view: Content,
        size: CGSize,
        appearance: CatalogAppearance,
        windowTitle: String
    ) throws -> Data {
        let host = OffscreenRenderHost(
            rootView: view,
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

        inputMonitor.refreshInputDevices()
        await configureViewModel(viewModel, for: scene)

        let rootView: AnyView
        switch scene {
        case .liveNoticeOverlay:
            rootView = AnyView(
                ContentView(viewModel: viewModel)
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
                ContentView(viewModel: viewModel)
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
            rootView = AnyView(ContentView(viewModel: viewModel))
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

    private func configureViewModel(_ viewModel: PhaslitViewModel, for scene: CatalogSceneID) async {
        viewModel.refreshProcesses()
        viewModel.visualizationMode = .map2D
        viewModel.isMenuBarResidentEnabled = true
        viewModel.hideDockIconWhenWindowClosed = false
        viewModel.inputMonitor.isExpanded = false

        switch scene {
        case .liveActiveDSP:
            viewModel.selectInputMode(.liveCapture)
            viewModel.selectSource(optionID: viewModel.systemAudioSourceOption.id)
            _ = viewModel.applyPreset(id: "builtin.vocal-isolate")
            viewModel.isFrequencyFilterExpanded = true
            viewModel.start()

        case .liveStoppedDSP:
            viewModel.selectInputMode(.liveCapture)
            viewModel.selectSource(optionID: viewModel.systemAudioSourceOption.id)
            viewModel.isFrequencyFilterExpanded = true

        case .liveBypassDSP:
            viewModel.selectInputMode(.liveCapture)
            viewModel.selectSource(optionID: viewModel.systemAudioSourceOption.id)
            _ = viewModel.applyPreset(id: "builtin.vocal-isolate")
            viewModel.isFrequencyFilterExpanded = true
            viewModel.start()
            viewModel.bypass = true

        case .liveCurve1D:
            viewModel.selectInputMode(.liveCapture)
            viewModel.selectSource(optionID: viewModel.systemAudioSourceOption.id)
            _ = viewModel.applyPreset(id: "builtin.vocal-isolate")
            viewModel.visualizationMode = .curve1D
            viewModel.isFrequencyFilterExpanded = false
            viewModel.start()

        case .livePermissionDenied:
            viewModel.selectInputMode(.liveCapture)
            viewModel.handleApplicationDidBecomeActive()

        case .liveNoticeOverlay:
            viewModel.selectInputMode(.liveCapture)
            viewModel.selectSource(optionID: viewModel.systemAudioSourceOption.id)
            _ = viewModel.applyPreset(id: "builtin.vocal-isolate")
            viewModel.isFrequencyFilterExpanded = false
            viewModel.start()

        case .liveErrorOverlay:
            viewModel.selectInputMode(.liveCapture)
            viewModel.selectSource(optionID: viewModel.systemAudioSourceOption.id)
            viewModel.isFrequencyFilterExpanded = false

        case .fileIdle:
            viewModel.selectInputMode(.filePlayback)
            viewModel.isFrequencyFilterExpanded = false

        case .filePlayingSpeed:
            viewModel.selectInputMode(.filePlayback)
            _ = viewModel.applyPreset(id: "builtin.left-guitar")
            viewModel.isFrequencyFilterExpanded = false
            viewModel.loadAudioFile(at: URL(fileURLWithPath: "/tmp/Demo_Session_Mix_48kHz.wav"))
            viewModel.playFile()
            viewModel.seekFile(to: 58.0)
            viewModel.setPlaybackRate(0.75)
            viewModel.setLoopPointA(at: 48.0)
            viewModel.setLoopPointB(at: 72.5)
            viewModel.setLoopEnabled(true)

        case .filePausedABLoop:
            viewModel.selectInputMode(.filePlayback)
            _ = viewModel.applyPreset(id: "builtin.left-guitar")
            viewModel.isFrequencyFilterExpanded = false
            viewModel.loadAudioFile(at: URL(fileURLWithPath: "/tmp/Demo_Session_Mix_48kHz.wav"))
            viewModel.playFile()
            viewModel.seekFile(to: 64.0)
            viewModel.setLoopPointA(at: 48.0)
            viewModel.setLoopPointB(at: 72.5)
            viewModel.setLoopEnabled(true)
            viewModel.pauseFile()

        case .inputMonitorTab:
            viewModel.selectInputMode(.liveCapture)
            viewModel.selectSource(optionID: viewModel.systemAudioSourceOption.id)
            viewModel.isFrequencyFilterExpanded = false
            viewModel.inputMonitor.isExpanded = true
            await viewModel.inputMonitor.startMonitoringAsync()
            #expect(viewModel.inputMonitor.isRunning)
            viewModel.inputMonitor.pollLevelSnapshot()
            viewModel.inputMonitor.pollLatencyMetrics()

        case .narrowSingleColumn:
            viewModel.selectInputMode(.liveCapture)
            viewModel.selectSource(optionID: viewModel.systemAudioSourceOption.id)
            _ = viewModel.applyPreset(id: "builtin.vocal-isolate")
            viewModel.isFrequencyFilterExpanded = false
            viewModel.start()

        case .settingsGeneral, .settingsAudio:
            break
        }
    }
}

// MARK: - Settings Catalog Preview Views (Aligned with docs/design.md Section 2.2)

private struct CatalogSettingsGeneralPreview: View {
    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            SectionHeader("一般", subtitle: "メニューバー常駐と Dock 表示")
            SurfaceCard {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                    Toggle("メニューバーに常駐", isOn: .constant(true))
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                    Toggle("閉じたとき Dock を隠す", isOn: .constant(true))
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                    Text("メニューバー常駐が有効なとき、メインウィンドウを閉じても音声処理とメニューバー操作を維持します。")
                        .font(DesignTokens.Typography.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct CatalogSettingsAudioPreview: View {
    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            SectionHeader("オーディオ", subtitle: "FFT サイズ・出力先・入力モニターバッファ")
            SurfaceCard {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                    HStack {
                        Text("FFT サイズ")
                            .font(DesignTokens.Typography.parameterLabel)
                        Spacer()
                        Picker("FFT サイズ", selection: .constant(0)) {
                            Text("標準 (2048)").tag(0)
                            Text("低遅延 (1024)").tag(1)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 220)
                    }

                    Divider()

                    HStack {
                        Text("出力先")
                            .font(DesignTokens.Typography.parameterLabel)
                        Spacer()
                        Text("Studio Headphones (48.0 kHz)")
                            .font(DesignTokens.Typography.numericCaption)
                            .foregroundStyle(.secondary)
                    }

                    Divider()

                    HStack {
                        Text("入力モニターバッファ")
                            .font(DesignTokens.Typography.parameterLabel)
                        Spacer()
                        Picker("入力モニターバッファ", selection: .constant(128)) {
                            Text("64").tag(64)
                            Text("128").tag(128)
                            Text("256").tag(256)
                            Text("512").tag(512)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 220)
                    }

                    Text("48 kHz 時の推定遅延: FFT 2048 = 42.7 ms / 入力モニター 128 frames ≈ 5.3 ms")
                        .font(DesignTokens.Typography.numericCaption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
