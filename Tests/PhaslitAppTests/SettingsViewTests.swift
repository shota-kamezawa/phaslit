import AppKit
import PhaslitApplication
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitFilePlayback
import PhaslitInputMonitor
import PhaslitLiveCapture
import SwiftUI
import Testing

@testable import PhaslitApp

@Suite("Settings View Tests", .serialized)
@MainActor
struct SettingsViewTests {
    @Test("SettingsView tabs render cleanly offscreen in Light and Dark appearances")
    func settingsTabsRenderOffscreen() throws {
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
            processFetcher: { [] },
            observerStarter: { _ in {} },
            outputDeviceCatalog: outputCatalog
        )
        defer { viewModel.shutdown() }

        viewModel.isMenuBarResidentEnabled = true
        viewModel.hideDockIconWhenWindowClosed = true
        viewModel.selectOutputDevice(.device(uid: studioHeadphones.uid))

        let size = CGSize(width: 520, height: 340)
        for tab in SettingsTab.allCases {
            for appearance in [NSAppearance.Name.aqua, NSAppearance.Name.darkAqua] {
                let uiState = SettingsUIState(selectedTab: tab)
                let host = OffscreenRenderHost(
                    rootView: SettingsView(viewModel: viewModel, uiState: uiState),
                    appearanceName: appearance,
                    size: size,
                    windowTitle: "Settings — \(tab.label)"
                )
                defer { host.tearDown() }
                host.pumpRunLoop(for: 0.1)

                let pngData = try host.capturePNG()
                #expect(!pngData.isEmpty)
                OffscreenTestFixtures.assertValidPNG(
                    pngData,
                    expectedSize: size,
                    minimumDistinctColors: 8,
                    sceneName: "settings-\(tab.rawValue)-\(appearance.rawValue)"
                )
            }
        }
    }

    @Test("Low-frequency settings persist with schemaVersion 1 and synchronize bidirectionally")
    func settingsPersistenceAndSync() {
        let store = InMemorySettingsStore(
            initial: PersistedAppSettings(
                schemaVersion: PersistedAppSettings.currentSchemaVersion,
                menuBarResidentEnabled: false,
                hideDockIconWhenWindowClosed: false,
                isFrequencyFilterExpanded: false,
                fftPreset: .standard,
                inputMonitor: PersistedInputMonitorSettings(bufferSize: .frames128, isExpanded: true),
                selectedOutputDeviceUID: nil
            )
        )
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
            settingsStore: store,
            restorePersistedParameters: true,
            processFetcher: { [] },
            observerStarter: { _ in {} },
            outputDeviceCatalog: outputCatalog
        )
        defer { viewModel.shutdown() }

        // Mutate every setting hosted in SettingsView.
        viewModel.isMenuBarResidentEnabled = true
        viewModel.hideDockIconWhenWindowClosed = true
        viewModel.selectedFFTPreset = .lowLatency
        viewModel.selectOutputDevice(.device(uid: studioHeadphones.uid))
        viewModel.inputMonitor.selectBufferSize(frames: 256)

        let saved = store.load()
        #expect(saved.schemaVersion == 1)
        #expect(saved.menuBarResidentEnabled == true)
        #expect(saved.hideDockIconWhenWindowClosed == true)
        #expect(saved.fftPreset == .lowLatency)
        #expect(saved.selectedOutputDeviceUID == studioHeadphones.uid)
        #expect(saved.inputMonitor.bufferSize == .frames256)
        // Legacy collapse flags remain backward-compatible in schema v1.
        #expect(saved.isFrequencyFilterExpanded == false)
        #expect(saved.inputMonitor.isExpanded == true)

        // Non-persisted UI tab states always start at their defaults.
        let mainUIState = MainWindowUIState()
        #expect(mainUIState.selectedInspectorTab == .spatialDSP)
        #expect(viewModel.filePlaybackUIState.selectedTab == .speedAndKey)
    }

    @Test("SettingsTab exposes localized labels and SF Symbols for general and audio tabs")
    func settingsTabMetadata() {
        #expect(SettingsTab.general.label == "一般")
        #expect(SettingsTab.audio.label == "オーディオ")
        #expect(!SettingsTab.general.systemImage.isEmpty)
        #expect(!SettingsTab.audio.systemImage.isEmpty)
    }
}
