import AppKit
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

@Suite("Settings View Tests", .serialized)
@MainActor
struct SettingsViewTests {
    @Test("SettingsView two-pane layout renders cleanly offscreen at default and minimum sizes")
    func settingsTabsRenderOffscreen() throws {
        try PhaslitL10n.withLanguage(.en) {
            #expect(PhaslitL10n.currentLanguage == .en)
            try runSettingsTabsRenderOffscreen()
        }
    }

    private func runSettingsTabsRenderOffscreen() throws {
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

        let sizes: [(name: String, size: CGSize)] = [
            ("default", SettingsLayoutMetrics.defaultSize),
            ("min", SettingsLayoutMetrics.minSize),
        ]
        for entry in sizes {
            for tab in SettingsTab.allCases {
                for appearance in [NSAppearance.Name.aqua, NSAppearance.Name.darkAqua] {
                    let uiState = SettingsUIState(selectedTab: tab)
                    let host = OffscreenRenderHost(
                        rootView: SettingsView(viewModel: viewModel, uiState: uiState),
                        appearanceName: appearance,
                        size: entry.size,
                        windowTitle: "Settings — \(tab.label)"
                    )
                    defer { host.tearDown() }
                    host.pumpRunLoop(for: 0.1)

                    let pngData = try host.capturePNG()
                    #expect(!pngData.isEmpty)
                    OffscreenTestFixtures.assertValidPNG(
                        pngData,
                        expectedSize: entry.size,
                        minimumDistinctColors: 8,
                        sceneName: "settings-\(tab.rawValue)-\(entry.name)-\(appearance.rawValue)"
                    )
                }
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
        viewModel.checkForUpdatesOnLaunch = false
        viewModel.selectedFFTPreset = .lowLatency
        viewModel.selectOutputDevice(.device(uid: studioHeadphones.uid))
        viewModel.inputMonitor.selectBufferSize(frames: 256)

        let saved = store.load()
        #expect(saved.schemaVersion == 1)
        #expect(saved.menuBarResidentEnabled == true)
        #expect(saved.hideDockIconWhenWindowClosed == true)
        #expect(saved.checkForUpdatesOnLaunch == false)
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

    @Test("SettingsTab exposes localized labels and SF Symbols for general and audio categories")
    func settingsTabMetadata() {
        PhaslitL10n.withLanguage(.en) {
            #expect(SettingsTab.general.label == "General")
            #expect(SettingsTab.audio.label == "Audio")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(SettingsTab.general.label == "一般")
            #expect(SettingsTab.audio.label == "オーディオ")
        }
        #expect(!SettingsTab.general.systemImage.isEmpty)
        #expect(!SettingsTab.audio.systemImage.isEmpty)
    }

    @Test("SettingsLayoutMetrics defines compact resizable two-pane bounds")
    func settingsLayoutMetricsBounds() {
        #expect(SettingsLayoutMetrics.minWidth > SettingsLayoutMetrics.sidebarWidth)
        #expect(SettingsLayoutMetrics.defaultWidth >= SettingsLayoutMetrics.minWidth)
        #expect(SettingsLayoutMetrics.defaultHeight >= SettingsLayoutMetrics.minHeight)
        #expect(SettingsLayoutMetrics.defaultSize.width == SettingsLayoutMetrics.defaultWidth)
        #expect(SettingsLayoutMetrics.defaultSize.height == SettingsLayoutMetrics.defaultHeight)
        #expect(SettingsLayoutMetrics.minSize.width == SettingsLayoutMetrics.minWidth)
        #expect(SettingsLayoutMetrics.minSize.height == SettingsLayoutMetrics.minHeight)
    }

    @Test(
        "SettingsView fits both categories without vertical scrolling at default size in English and Japanese",
        arguments: [PhaslitLanguage.en, PhaslitLanguage.ja]
    )
    func settingsDefaultSizeFitsWithoutScrolling(language: PhaslitLanguage) throws {
        try PhaslitL10n.withLanguage(language) {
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

            let size = SettingsLayoutMetrics.defaultSize
            for tab in SettingsTab.allCases {
                let uiState = SettingsUIState(selectedTab: tab)
                let hostingView = NSHostingView(
                    rootView: SettingsView(viewModel: viewModel, uiState: uiState)
                        .frame(width: size.width, height: size.height)
                )
                hostingView.frame = NSRect(origin: .zero, size: size)

                let window = NSWindow(
                    contentRect: NSRect(origin: CGPoint(x: 80, y: 80), size: size),
                    styleMask: [.titled, .closable],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.contentView = hostingView
                window.makeKeyAndOrderFront(nil)
                defer {
                    window.contentView = nil
                    window.orderOut(nil)
                    window.close()
                }

                let deadline = Date().addingTimeInterval(0.1)
                while Date() < deadline {
                    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
                }
                hostingView.layoutSubtreeIfNeeded()
                window.displayIfNeeded()

                var scrollViews: [NSScrollView] = []
                collectScrollViews(in: hostingView, into: &scrollViews)
                #expect(!scrollViews.isEmpty, "Expected detail ScrollView for \(tab.rawValue) [\(language.rawValue)]")
                for scroll in scrollViews {
                    let docHeight = try #require(scroll.documentView).frame.height
                    let viewportHeight = scroll.contentView.bounds.height
                    #expect(
                        docHeight <= viewportHeight + 1.0,
                        "Settings \(tab.rawValue) [\(language.rawValue)] overflowed vertically: doc=\(docHeight), viewport=\(viewportHeight)"
                    )
                }
            }
        }
    }

    @Test("SettingsUIState tracks category selection and hover transitions")
    func settingsUIStateSelectionAndHover() {
        let uiState = SettingsUIState()
        #expect(uiState.selectedTab == .general)
        #expect(uiState.hoveredTab == nil)

        uiState.hoveredTab = .audio
        #expect(uiState.hoveredTab == .audio)
        uiState.selectedTab = .audio
        #expect(uiState.selectedTab == .audio)
        uiState.hoveredTab = nil
        #expect(uiState.hoveredTab == nil)
    }

    private func collectScrollViews(in view: NSView, into result: inout [NSScrollView]) {
        if let scrollView = view as? NSScrollView {
            result.append(scrollView)
        }
        for subview in view.subviews {
            collectScrollViews(in: subview, into: &result)
        }
    }
}
