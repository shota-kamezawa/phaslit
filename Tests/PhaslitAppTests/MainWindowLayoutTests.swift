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

@Suite("MainWindowLayout Tests", .serialized)
@MainActor
struct MainWindowLayoutTests {
    @Test("MainWindowLayoutMetrics defines laptop-friendly defaults and stable column math")
    func layoutMetricsAndColumnMath() {
        // Default size fits comfortably on 13-14 inch laptops (e.g. 1280x800 / 1440x900).
        #expect(MainWindowLayoutMetrics.defaultWidth <= 960)
        #expect(MainWindowLayoutMetrics.defaultHeight <= 700)
        #expect(MainWindowLayoutMetrics.defaultWidth >= MainWindowLayoutMetrics.twoColumnBreakpoint)
        #expect(MainWindowLayoutMetrics.minWidth < MainWindowLayoutMetrics.twoColumnBreakpoint)
        #expect(MainWindowLayoutMetrics.minHeight <= MainWindowLayoutMetrics.defaultHeight)

        let breakpoint = MainWindowLayoutMetrics.twoColumnContentBreakpoint
        #expect(MainWindowLayoutMetrics.isTwoColumn(contentWidth: breakpoint))
        #expect(MainWindowLayoutMetrics.isTwoColumn(contentWidth: breakpoint + 100))
        #expect(!MainWindowLayoutMetrics.isTwoColumn(contentWidth: breakpoint - 1))
        #expect(!MainWindowLayoutMetrics.isTwoColumn(contentWidth: .nan))
        #expect(!MainWindowLayoutMetrics.isTwoColumn(contentWidth: .infinity))

        let defaultContentWidth =
            MainWindowLayoutMetrics.defaultWidth - MainWindowLayoutMetrics.contentHorizontalPadding * 2
        let widths = MainWindowLayoutMetrics.columnWidths(contentWidth: defaultContentWidth)
        #expect(widths.leading + widths.trailing + MainWindowLayoutMetrics.columnSpacing == defaultContentWidth)
        #expect(widths.leading > widths.trailing)
        #expect(widths.leading >= 340)
        #expect(widths.trailing >= 300)

        // Clamps extreme ratios and handles non-finite inputs safely.
        let clampedLow = MainWindowLayoutMetrics.columnWidths(contentWidth: 800, spacing: 20, leadingWidthRatio: 0.05)
        #expect(clampedLow.leading == 195)
        #expect(clampedLow.trailing == 585)
        let clampedHigh = MainWindowLayoutMetrics.columnWidths(contentWidth: 800, spacing: 20, leadingWidthRatio: 0.95)
        #expect(clampedHigh.leading == 585)
        #expect(clampedHigh.trailing == 195)
        let nonFinite = MainWindowLayoutMetrics.columnWidths(contentWidth: .nan, spacing: .nan, leadingWidthRatio: .nan)
        #expect(nonFinite.leading > 0)
        #expect(nonFinite.trailing > 0)
    }

    @Test("AdaptiveTwoColumnLayout places children side by side when wide and stacked when narrow")
    func adaptiveTwoColumnLayoutPlacement() {
        let recorder = FrameRecorder()

        let wideHost = GenericViewHost(
            rootView: AdaptiveTwoColumnLayout(
                breakpoint: 668,
                columnSpacing: 14,
                stackSpacing: 12,
                leadingWidthRatio: 0.53,
                minTwoColumnHeight: 400
            ) {
                FrameReportingBox(id: "leading", idealHeight: 200, recorder: recorder)
                FrameReportingBox(id: "trailing", idealHeight: 260, recorder: recorder)
            },
            size: CGSize(width: 828, height: 420)
        )
        defer { wideHost.tearDown() }
        wideHost.layoutAndPump()

        let wideLeading = recorder.frames["leading"]
        let wideTrailing = recorder.frames["trailing"]
        #expect(wideLeading != nil)
        #expect(wideTrailing != nil)
        if let wideLeading, let wideTrailing {
            #expect(abs(wideLeading.minY - wideTrailing.minY) < 1.0)
            #expect(wideLeading.maxX + 13.0 <= wideTrailing.minX)
            #expect(wideLeading.width > wideTrailing.width)
            #expect(wideLeading.height >= 399.0)
            #expect(wideTrailing.height >= 399.0)
        }

        recorder.frames.removeAll()
        let narrowHost = GenericViewHost(
            rootView: AdaptiveTwoColumnLayout(
                breakpoint: 668,
                columnSpacing: 14,
                stackSpacing: 12,
                leadingWidthRatio: 0.53,
                minTwoColumnHeight: 400
            ) {
                FrameReportingBox(id: "leading", idealHeight: 180, recorder: recorder)
                FrameReportingBox(id: "trailing", idealHeight: 220, recorder: recorder)
            },
            size: CGSize(width: 428, height: 500)
        )
        defer { narrowHost.tearDown() }
        narrowHost.layoutAndPump()

        let narrowLeading = recorder.frames["leading"]
        let narrowTrailing = recorder.frames["trailing"]
        #expect(narrowLeading != nil)
        #expect(narrowTrailing != nil)
        if let narrowLeading, let narrowTrailing {
            #expect(abs(narrowLeading.minX - narrowTrailing.minX) < 1.0)
            #expect(abs(narrowLeading.width - 428.0) < 1.0)
            #expect(abs(narrowTrailing.width - 428.0) < 1.0)
            #expect(narrowLeading.maxY + 11.0 <= narrowTrailing.minY)
        }
    }

    @Test("AdaptiveTwoColumnLayout with fixedTwoColumnHeight decouples column heights from taller sibling")
    func adaptiveTwoColumnLayoutFixedHeightDecouplesColumns() {
        let recorder = FrameRecorder()

        let host = GenericViewHost(
            rootView: AdaptiveTwoColumnLayout(
                breakpoint: 668,
                columnSpacing: 12,
                stackSpacing: 12,
                leadingWidthRatio: 0.55,
                fixedTwoColumnHeight: 420
            ) {
                FrameReportingBox(id: "leading", idealHeight: 180, recorder: recorder)
                FrameReportingBox(id: "trailing", idealHeight: 820, recorder: recorder)
            },
            size: CGSize(width: 868, height: 420)
        )
        defer { host.tearDown() }
        host.layoutAndPump()

        let leading = recorder.frames["leading"]
        let trailing = recorder.frames["trailing"]
        #expect(leading != nil)
        #expect(trailing != nil)
        if let leading, let trailing {
            #expect(abs(leading.minY - trailing.minY) < 1.0)
            // Leading column must stay at fixedTwoColumnHeight (420) and never stretch to trailing's 820.
            #expect(abs(leading.height - 420.0) < 1.0)
            #expect(trailing.height >= 800.0)
            #expect(leading.maxX + 11.0 <= trailing.minX)
        }
    }

    @Test(
        "Default window size fits all primary controls without vertical scrolling across modes and tabs in English and Japanese",
        arguments: [PhaslitLanguage.en, PhaslitLanguage.ja]
    )
    func defaultWindowFitsWithoutVerticalScrolling(language: PhaslitLanguage) throws {
        try PhaslitL10n.withLanguage(language) {
            #expect(PhaslitL10n.currentLanguage == language)
            try runDefaultWindowFitsWithoutVerticalScrolling()
        }
    }

    private func runDefaultWindowFitsWithoutVerticalScrolling() throws {
        let liveBackend = LayoutTestLiveBackend()
        let fileBackend = LayoutTestFileBackend()
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend),
            parameterStore: SpatialParameterStore(),
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )
        let uiState = MainWindowUIState()

        let defaultSize = CGSize(
            width: MainWindowLayoutMetrics.defaultWidth,
            height: MainWindowLayoutMetrics.defaultHeight
        )
        let host = LayoutContentViewHost(viewModel: viewModel, uiState: uiState, size: defaultSize)
        defer {
            viewModel.shutdown()
            host.tearDown()
        }

        // 1. Live capture mode + Spatial DSP tab (always-expanded frequency filter).
        viewModel.selectInputMode(.liveCapture)
        viewModel.setLivePitchTranspose(semitones: -2)
        viewModel.makeupGainDb = 6.0
        #expect(viewModel.isLivePitchTransposeEnabled)
        viewModel.start()
        viewModel.visualizationMode = .map2D
        uiState.selectedInspectorTab = .spatialDSP
        host.layoutAndPump()

        for scroll in host.allScrollViews() {
            let docHeight = try #require(scroll.documentView).frame.height
            let viewportHeight = scroll.contentView.bounds.height
            #expect(
                docHeight <= viewportHeight + 1.0,
                "Live mode (DSP tab) overflowed vertically: doc=\(docHeight), viewport=\(viewportHeight)"
            )
        }

        let liveSpectrumFrame = try #require(host.elementFrame(for: "spectrumSection"))
        let liveHeaderFrame = try #require(host.elementFrame(for: "headerSection"))
        let liveFooterFrame = try #require(host.elementFrame(for: "footerSection"))

        // 2. Switch to Input Monitor tab -> spectrum, header, and footer frames stay invariant.
        uiState.selectedInspectorTab = .inputMonitor
        host.layoutAndPump()
        for scroll in host.allScrollViews() {
            let docHeight = try #require(scroll.documentView).frame.height
            let viewportHeight = scroll.contentView.bounds.height
            #expect(
                docHeight <= viewportHeight + 1.0,
                "Live mode (Input Monitor tab) overflowed vertically: doc=\(docHeight), viewport=\(viewportHeight)"
            )
        }
        assertFramesMatch(try #require(host.elementFrame(for: "spectrumSection")), liveSpectrumFrame)
        assertFramesMatch(try #require(host.elementFrame(for: "headerSection")), liveHeaderFrame)
        assertFramesMatch(try #require(host.elementFrame(for: "footerSection")), liveFooterFrame)

        // 3. File playback mode (speed & key tab, then A-B loop tab) -> no scrolling and zero layout shift.
        uiState.selectedInspectorTab = .spatialDSP
        viewModel.loadAudioFile(at: URL(fileURLWithPath: "/tmp/layout-test.wav"))
        viewModel.setLoopPointA(at: 5.0)
        viewModel.setLoopPointB(at: 20.0)
        viewModel.playFile()
        viewModel.filePlaybackUIState.selectedTab = .speedAndKey
        host.layoutAndPump()

        for scroll in host.allScrollViews() {
            let docHeight = try #require(scroll.documentView).frame.height
            let viewportHeight = scroll.contentView.bounds.height
            #expect(
                docHeight <= viewportHeight + 1.0,
                "File mode (speed/key) overflowed vertically: doc=\(docHeight), viewport=\(viewportHeight)"
            )
        }
        assertFramesMatch(try #require(host.elementFrame(for: "spectrumSection")), liveSpectrumFrame)
        assertFramesMatch(try #require(host.elementFrame(for: "footerSection")), liveFooterFrame)

        viewModel.filePlaybackUIState.selectedTab = .abLoop
        host.layoutAndPump()
        assertFramesMatch(try #require(host.elementFrame(for: "spectrumSection")), liveSpectrumFrame)
        assertFramesMatch(try #require(host.elementFrame(for: "footerSection")), liveFooterFrame)

        // 4. Toggle 1D curve and bypass -> spectrum card frame remains invariant.
        viewModel.visualizationMode = .curve1D
        viewModel.bypass = true
        host.layoutAndPump()
        assertFramesMatch(try #require(host.elementFrame(for: "spectrumSection")), liveSpectrumFrame)
        assertFramesMatch(try #require(host.elementFrame(for: "headerSection")), liveHeaderFrame)
        assertFramesMatch(try #require(host.elementFrame(for: "footerSection")), liveFooterFrame)

        // 5. Motion axis with widest readout ("Backing -1.00") fits without vertical scrolling.
        viewModel.bypass = false
        viewModel.axis = .motion
        viewModel.pan = -1.0
        host.layoutAndPump()
        for scroll in host.allScrollViews() {
            let docHeight = try #require(scroll.documentView).frame.height
            let viewportHeight = scroll.contentView.bounds.height
            #expect(
                docHeight <= viewportHeight + 1.0,
                "Motion axis (Backing -1.00) overflowed vertically: doc=\(docHeight), viewport=\(viewportHeight)"
            )
        }
        assertFramesMatch(try #require(host.elementFrame(for: "spectrumSection")), liveSpectrumFrame)
        assertFramesMatch(try #require(host.elementFrame(for: "headerSection")), liveHeaderFrame)
        assertFramesMatch(try #require(host.elementFrame(for: "footerSection")), liveFooterFrame)
    }

    @Test("Window resize between two-column and single-column preserves spectrum attachment and avoids clipping")
    func resizeAndModeTransitionsPreserveSpectrumAttachment() {
        PhaslitL10n.withLanguage(.en) {
            #expect(PhaslitL10n.currentLanguage == .en)
            runResizeAndModeTransitionsPreserveSpectrumAttachment()
        }
    }

    private func runResizeAndModeTransitionsPreserveSpectrumAttachment() {
        let buffer = SpatialSpectrumBuffer()
        let liveBackend = LayoutTestLiveBackend()
        let fileBackend = LayoutTestFileBackend()
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend),
            parameterStore: SpatialParameterStore(),
            spectrumBuffer: buffer,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )
        let uiState = MainWindowUIState()

        let host = LayoutContentViewHost(
            viewModel: viewModel,
            uiState: uiState,
            size: CGSize(
                width: MainWindowLayoutMetrics.defaultWidth,
                height: MainWindowLayoutMetrics.defaultHeight
            )
        )
        defer {
            viewModel.shutdown()
            host.tearDown()
        }

        let initiallyAttached = host.pumpRunLoop(timeout: 1.0) {
            viewModel.isVisualizationAttached
        }
        #expect(initiallyAttached)

        viewModel.makeupGainDb = 4.5
        viewModel.start()
        #expect(viewModel.isSpectrumRenderingActive)
        #expect(buffer.isConsumerActive)

        // Shrink below breakpoint (1-column fallback) at minimum window size.
        host.resize(
            to: CGSize(
                width: MainWindowLayoutMetrics.minWidth,
                height: MainWindowLayoutMetrics.minHeight
            )
        )
        host.layoutAndPump()
        #expect(viewModel.isVisualizationAttached)
        #expect(viewModel.isSpectrumRenderingActive)

        // Expand back to wide 2-column window and toggle modes and visualization mode.
        host.resize(to: CGSize(width: 1_040, height: 740))
        viewModel.loadAudioFile(at: URL(fileURLWithPath: "/tmp/resize-test.wav"))
        viewModel.playFile()
        host.layoutAndPump()
        #expect(viewModel.isVisualizationAttached)
        #expect(viewModel.isSpectrumRenderingActive)

        // Toggle 1D curve and back to 2D map.
        viewModel.visualizationMode = .curve1D
        host.layoutAndPump()
        #expect(!viewModel.isSpectrumRenderingActive)

        viewModel.visualizationMode = .map2D
        let reattached = host.pumpRunLoop(timeout: 1.0) {
            viewModel.isVisualizationAttached && viewModel.isSpectrumRenderingActive
        }
        #expect(reattached)

        // Drop target overlay toggles cleanly without disrupting attachment.
        viewModel.selectInputMode(.liveCapture)
        viewModel.filePlaybackUIState.isDropTargeted = true
        host.layoutAndPump()
        viewModel.filePlaybackUIState.isDropTargeted = false
        host.layoutAndPump()
        #expect(viewModel.isVisualizationAttached)

        // Switching inspector tabs preserves visualization attachment across layouts.
        uiState.selectedInspectorTab = .inputMonitor
        host.layoutAndPump()
        #expect(viewModel.isVisualizationAttached)

        host.resize(
            to: CGSize(
                width: MainWindowLayoutMetrics.minWidth,
                height: MainWindowLayoutMetrics.minHeight
            )
        )
        host.layoutAndPump()
        #expect(viewModel.isVisualizationAttached)

        uiState.selectedInspectorTab = .spatialDSP
        host.resize(
            to: CGSize(
                width: MainWindowLayoutMetrics.defaultWidth,
                height: MainWindowLayoutMetrics.defaultHeight
            )
        )
        host.layoutAndPump()
        #expect(viewModel.isVisualizationAttached)
    }

    @Test(
        "Output device picker, non-displacing fallback notice overlay, and input monitor feedback warning lay out cleanly"
    )
    func outputDeviceUIAndFeedbackWarningLayout() throws {
        try PhaslitL10n.withLanguage(.en) {
            #expect(PhaslitL10n.currentLanguage == .en)
            try runOutputDeviceUIAndFeedbackWarningLayout()
        }
    }

    private func runOutputDeviceUIAndFeedbackWarningLayout() throws {
        let builtInSpeakers = AudioOutputDevice(
            id: 10,
            uid: "builtin-speakers",
            name: "MacBook Pro スピーカー",
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .builtIn,
            isDefault: true
        )
        let usbDAC = AudioOutputDevice(
            id: 20,
            uid: "usb-dac",
            name: "USB DAC",
            outputChannelCount: 2,
            sampleRate: 96_000,
            transportType: .usb,
            isDefault: false
        )
        let builtInMic = AudioInputDevice(
            id: 100,
            uid: "builtin-mic",
            name: "MacBook Pro マイク",
            inputChannelCount: 1,
            sampleRate: 48_000,
            transportType: .builtIn,
            isDefault: true
        )

        let monitorEngine = InputMonitorAudioEngine(
            backend: LayoutTestMonitorBackend(),
            permissionChecker: LayoutTestMicPermissionChecker(),
            deviceCatalog: LayoutTestInputDeviceCatalog(devices: [builtInMic], defaultDevice: builtInMic),
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0
        )
        let inputMonitor = InputMonitorViewModel(
            engine: monitorEngine,
            deviceObserverFactory: NoOpAudioInputDeviceObserverFactory(),
            outputDeviceProvider: { builtInSpeakers }
        )
        let outputCatalog = LayoutTestOutputDeviceCatalog(
            devices: [builtInSpeakers, usbDAC],
            defaultDevice: builtInSpeakers
        )
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: LayoutTestLiveBackend()),
            fileEngine: AudioFilePlaybackEngine(backend: LayoutTestFileBackend()),
            parameterStore: SpatialParameterStore(),
            processFetcher: { [] },
            observerStarter: { _ in {} },
            outputDeviceCatalog: outputCatalog,
            inputMonitor: inputMonitor
        )
        inputMonitor.refreshInputDevices()
        let uiState = MainWindowUIState()

        let defaultSize = CGSize(
            width: MainWindowLayoutMetrics.defaultWidth,
            height: MainWindowLayoutMetrics.defaultHeight
        )
        let host = LayoutContentViewHost(viewModel: viewModel, uiState: uiState, size: defaultSize)
        defer {
            viewModel.shutdown()
            host.tearDown()
        }

        #expect(viewModel.outputDeviceOptions.count == 2)
        #expect(viewModel.selectedOutputDeviceOptionID == viewModel.systemDefaultOutputDeviceOption.id)
        host.layoutAndPump()

        #expect(host.elementFrame(for: "statusNoticeBanner") == nil)
        #expect(host.elementFrame(for: "inputMonitorFeedbackWarningBanner") == nil)

        let baselineSpectrumFrame = try #require(host.elementFrame(for: "spectrumSection"))

        for scroll in host.allScrollViews() {
            let docHeight = try #require(scroll.documentView).frame.height
            let viewportHeight = scroll.contentView.bounds.height
            #expect(
                docHeight <= viewportHeight + 1.0,
                "Default layout with output device picker overflowed vertically: doc=\(docHeight), viewport=\(viewportHeight)"
            )
        }

        // Explicit selection, fallback notice overlay, and input monitor tab with feedback-risk warning.
        viewModel.selectOutputDevice(.device(uid: usbDAC.uid))
        #expect(!inputMonitor.hasFeedbackRisk)
        host.layoutAndPump()

        viewModel.handleOutputDeviceFallback(
            unavailableDeviceUID: usbDAC.uid,
            fallbackDevice: builtInSpeakers
        )
        uiState.selectedInspectorTab = .inputMonitor
        #expect(inputMonitor.hasFeedbackRisk)
        #expect(viewModel.statusNotice != nil)
        host.layoutAndPump()
        #expect(viewModel.isVisualizationAttached)

        // Non-displacing notice overlay must not shift the spectrum section.
        assertFramesMatch(try #require(host.elementFrame(for: "spectrumSection")), baselineSpectrumFrame)

        let noticeFrame = try #require(host.elementFrame(for: "statusNoticeBanner"))
        #expect(noticeFrame.width > 100 && noticeFrame.height > 16)

        let warningFrame = try #require(host.elementFrame(for: "inputMonitorFeedbackWarningBanner"))
        #expect(warningFrame.width > 100 && warningFrame.height > 16)

        // Minimum-width single-column layout stays attached and keeps both overlays within bounds.
        host.resize(
            to: CGSize(
                width: MainWindowLayoutMetrics.minWidth,
                height: MainWindowLayoutMetrics.minHeight
            )
        )
        host.layoutAndPump()
        let narrowNoticeFrame = try #require(host.elementFrame(for: "statusNoticeBanner"))
        #expect(narrowNoticeFrame.width > 0 && narrowNoticeFrame.width <= MainWindowLayoutMetrics.minWidth)
        #expect(narrowNoticeFrame.height > 0)
        let narrowWarningFrame = try #require(host.elementFrame(for: "inputMonitorFeedbackWarningBanner"))
        #expect(narrowWarningFrame.width > 0 && narrowWarningFrame.width <= MainWindowLayoutMetrics.minWidth)
        #expect(narrowWarningFrame.height > 0)
        #expect(viewModel.isVisualizationAttached)

        // Dismissing the fallback notice and switching back to USB DAC removes both banners.
        viewModel.dismissStatusNotice()
        viewModel.selectOutputDevice(.device(uid: usbDAC.uid))
        #expect(viewModel.statusNotice == nil)
        #expect(!inputMonitor.hasFeedbackRisk)
        host.layoutAndPump()
        #expect(host.elementFrame(for: "statusNoticeBanner") == nil)
        #expect(host.elementFrame(for: "inputMonitorFeedbackWarningBanner") == nil)
    }

    @Test(
        "Spectrum, dock, header, footer, and panel headers stay invariant across mode, panel, transport, and overlay transitions"
    )
    func layoutFramesRemainInvariantAcrossStateTransitions() async throws {
        try await PhaslitL10n.withLanguage(.en) {
            #expect(PhaslitL10n.currentLanguage == .en)
            try await runLayoutFramesRemainInvariantAcrossStateTransitions()
        }
    }

    private func runLayoutFramesRemainInvariantAcrossStateTransitions() async throws {
        let builtInSpeakers = AudioOutputDevice(
            id: 10,
            uid: "builtin-speakers",
            name: "MacBook Pro スピーカー",
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .builtIn,
            isDefault: true
        )
        let usbDAC = AudioOutputDevice(
            id: 20,
            uid: "usb-dac",
            name: "USB DAC",
            outputChannelCount: 2,
            sampleRate: 96_000,
            transportType: .usb,
            isDefault: false
        )
        let builtInMic = AudioInputDevice(
            id: 100,
            uid: "builtin-mic",
            name: "MacBook Pro マイク",
            inputChannelCount: 1,
            sampleRate: 48_000,
            transportType: .builtIn,
            isDefault: true
        )

        let liveBackend = LayoutTestLiveBackend()
        let fileBackend = LayoutTestFileBackend()
        let monitorBackend = LayoutTestMonitorBackend()
        let micPermissionChecker = LayoutTestMicPermissionChecker()
        let monitorEngine = InputMonitorAudioEngine(
            backend: monitorBackend,
            permissionChecker: micPermissionChecker,
            deviceCatalog: LayoutTestInputDeviceCatalog(devices: [builtInMic], defaultDevice: builtInMic),
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0
        )
        let inputMonitor = InputMonitorViewModel(
            engine: monitorEngine,
            deviceObserverFactory: NoOpAudioInputDeviceObserverFactory(),
            outputDeviceProvider: { builtInSpeakers }
        )
        let outputCatalog = LayoutTestOutputDeviceCatalog(
            devices: [builtInSpeakers, usbDAC],
            defaultDevice: builtInSpeakers
        )
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend),
            parameterStore: SpatialParameterStore(),
            processFetcher: { [] },
            observerStarter: { _ in {} },
            outputDeviceCatalog: outputCatalog,
            inputMonitor: inputMonitor
        )
        viewModel.selectOutputDevice(.device(uid: usbDAC.uid))
        inputMonitor.refreshInputDevices()
        let uiState = MainWindowUIState()

        let defaultSize = CGSize(
            width: MainWindowLayoutMetrics.defaultWidth,
            height: MainWindowLayoutMetrics.defaultHeight
        )
        let host = LayoutContentViewHost(viewModel: viewModel, uiState: uiState, size: defaultSize)
        defer {
            viewModel.shutdown()
            host.tearDown()
        }

        let trackedElementIDs = [
            "spectrumSection",
            "spectrumHeader",
            "spectrumPlotArea",
            "sourceDockSection",
            "headerSection",
            "headerBrand",
            "headerInputModePicker",
            "headerStatusBadge",
            "headerSettingsButton",
            "footerSection",
            "footerBypassButton",
            "footerOutputAndLatencyCluster",
            "footerOutputPicker",
            "footerLatencyPill",
            "footerPrimaryActionButton",
            "inspectorTabBar",
            "inspectorTabSpatialDSP",
            "inspectorTabInputMonitor",
        ]

        func captureBaseline() throws -> [String: CGRect] {
            var frames: [String: CGRect] = [:]
            for id in trackedElementIDs {
                let frame = try #require(host.elementFrame(for: id), "Missing frame for \(id)")
                frames[id] = frame
            }
            return frames
        }

        func assertMatchesBaseline(_ baseline: [String: CGRect], context: String) throws {
            for id in trackedElementIDs {
                let actual = try #require(host.elementFrame(for: id), "Missing frame for \(id) during \(context)")
                let expected = try #require(baseline[id])
                assertFramesMatch(actual, expected, context: "\(id) (\(context))")
            }
        }

        // Baseline: live capture stopped, 2D map, Spatial DSP tab.
        viewModel.selectInputMode(.liveCapture)
        viewModel.visualizationMode = .map2D
        uiState.selectedInspectorTab = .spatialDSP
        host.layoutAndPump()
        let baseline = try captureBaseline()
        #expect(abs((baseline["sourceDockSection"]?.height ?? 0) - DesignTokens.Layout.sourceDockHeight) <= 1.0)

        // Verify both inspector tabs occupy equal full halves of the tab bar (full clickable hit area).
        let tabBarFrame = try #require(baseline["inspectorTabBar"])
        let dspTabFrame = try #require(baseline["inspectorTabSpatialDSP"])
        let monitorTabFrame = try #require(baseline["inspectorTabInputMonitor"])
        #expect(abs(dspTabFrame.width - monitorTabFrame.width) <= 1.0)
        // inspectorTabBar has 3 pt horizontal padding on each side and DesignTokens.Spacing.xs (6 pt) gap.
        let expectedTabWidthSum = tabBarFrame.width - 3 * 2 - DesignTokens.Spacing.xs
        #expect(abs((dspTabFrame.width + monitorTabFrame.width) - expectedTabWidthSum) <= 1.0)

        // 1. Live capture start -> bypass ON -> transpose & HPF/LPF ON -> stop.
        viewModel.start()
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "live started")

        viewModel.bypass = true
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "live bypassed")

        viewModel.bypass = false
        viewModel.setLivePitchTranspose(semitones: -3)
        viewModel.hpfEnabled = true
        viewModel.lpfEnabled = true
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "live transpose + HPF/LPF enabled")

        // Switching axis to Motion and applying a Motion preset must preserve all layout frames.
        _ = viewModel.applyPreset(id: "builtin.mono-lead-riff")
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "live motion axis preset")

        viewModel.pan = -1.0
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "live motion axis Backing -1.00")

        viewModel.pan = 1.0
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "live motion axis Lead +1.00")

        viewModel.visualizationMode = .curve1D
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "live motion axis 1D curve")

        viewModel.visualizationMode = .map2D
        viewModel.axis = .space
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "live space axis restored")

        viewModel.stop()
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "live stopped")

        // 2. System audio permission denied guidance inside fixed-height live dock -> recovered.
        liveBackend.setStartError(.permissionDenied(status: nil))
        viewModel.start()
        #expect(viewModel.shouldShowPermissionGuidance)
        host.layoutAndPump()
        let liveGuidanceFrame = try #require(host.elementFrame(for: "livePermissionGuidance"))
        let dockBaselineFrame = try #require(baseline["sourceDockSection"])
        let spectrumBaselineFrame = try #require(baseline["spectrumSection"])
        assertFramesMatch(liveGuidanceFrame, dockBaselineFrame, context: "livePermissionGuidance inside dock")
        #expect(!liveGuidanceFrame.intersects(spectrumBaselineFrame))
        try assertMatchesBaseline(baseline, context: "live permission guidance")

        liveBackend.setStartError(nil)
        viewModel.retryAfterPermissionGrant()
        #expect(!viewModel.shouldShowPermissionGuidance)
        host.layoutAndPump()
        #expect(host.elementFrame(for: "livePermissionGuidance") == nil)
        try assertMatchesBaseline(baseline, context: "live permission recovered")
        viewModel.stop()
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "live stopped after recovery")

        // 3. 2D map <-> 1D curve toggle keeps spectrum card, header, and plot area identical.
        viewModel.visualizationMode = .curve1D
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "1D curve mode")

        viewModel.visualizationMode = .map2D
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "2D map mode restored")

        // 4. Inspector tab switch (Spatial DSP <-> Input Monitor) and monitor state/warning toggles.
        uiState.selectedInspectorTab = .inputMonitor
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "input monitor tab")
        let inputMonitorHeaderBaseline = try #require(host.elementFrame(for: "inputMonitorHeader"))

        await inputMonitor.startMonitoringAsync()
        #expect(inputMonitor.isRunning)
        #expect(!inputMonitor.hasFeedbackRisk)
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "input monitor running")
        assertFramesMatch(
            try #require(host.elementFrame(for: "inputMonitorHeader")),
            inputMonitorHeaderBaseline,
            context: "inputMonitorHeader (running)"
        )

        inputMonitor.setMonitoringEnabled(false)
        #expect(!inputMonitor.isRunning)
        viewModel.selectOutputDevice(.device(uid: builtInSpeakers.uid))
        #expect(inputMonitor.hasFeedbackRisk)
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "input monitor feedback warning")
        assertFramesMatch(
            try #require(host.elementFrame(for: "inputMonitorHeader")),
            inputMonitorHeaderBaseline,
            context: "inputMonitorHeader (feedback warning)"
        )

        // Microphone permission denied guidance inside Input Monitor tab -> recovered.
        micPermissionChecker.setStatus(.denied)
        await inputMonitor.startMonitoringAsync()
        #expect(inputMonitor.shouldShowPermissionGuidance)
        host.layoutAndPump()
        let micGuidanceFrame = try #require(host.elementFrame(for: "inputMonitorPermissionGuidance"))
        #expect(micGuidanceFrame.width > 100 && micGuidanceFrame.height > 40)
        #expect(!micGuidanceFrame.intersects(spectrumBaselineFrame))
        try assertMatchesBaseline(baseline, context: "input monitor permission guidance")
        assertFramesMatch(
            try #require(host.elementFrame(for: "inputMonitorHeader")),
            inputMonitorHeaderBaseline,
            context: "inputMonitorHeader (permission guidance)"
        )

        micPermissionChecker.setStatus(.authorized)
        await inputMonitor.startMonitoringAsync()
        #expect(!inputMonitor.shouldShowPermissionGuidance)
        #expect(inputMonitor.isRunning)
        host.layoutAndPump()
        #expect(host.elementFrame(for: "inputMonitorPermissionGuidance") == nil)
        try assertMatchesBaseline(baseline, context: "input monitor permission recovered")
        assertFramesMatch(
            try #require(host.elementFrame(for: "inputMonitorHeader")),
            inputMonitorHeaderBaseline,
            context: "inputMonitorHeader (permission recovered)"
        )
        inputMonitor.setMonitoringEnabled(false)
        #expect(!inputMonitor.isRunning)

        viewModel.selectOutputDevice(.device(uid: usbDAC.uid))
        #expect(!inputMonitor.hasFeedbackRisk)
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "input monitor stopped")
        assertFramesMatch(
            try #require(host.elementFrame(for: "inputMonitorHeader")),
            inputMonitorHeaderBaseline,
            context: "inputMonitorHeader (stopped)"
        )

        uiState.selectedInspectorTab = .spatialDSP
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "back to spatial DSP tab")

        // 5. Mode switch: live <-> file playback (idle -> loaded -> playing -> paused -> sub-tabs).
        viewModel.selectInputMode(.filePlayback)
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "file playback idle")

        viewModel.loadAudioFile(at: URL(fileURLWithPath: "/tmp/invariant-test.wav"))
        viewModel.setLoopPointA(at: 4.0)
        viewModel.setLoopPointB(at: 18.0)
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "file playback loaded")

        viewModel.playFile()
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "file playback playing")

        viewModel.setPlaybackRate(1.25)
        viewModel.setFilePitchTranspose(semitones: 2)
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "file playback latency increased")

        viewModel.resetPlaybackRate()
        viewModel.setFilePitchTransposeEnabled(false)
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "file playback latency decreased")

        viewModel.pauseFile()
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "file playback paused")

        viewModel.filePlaybackUIState.selectedTab = .abLoop
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "file playback A-B loop tab")

        viewModel.clearLoopPoints()
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "file playback A-B loop cleared")

        viewModel.filePlaybackUIState.selectedTab = .speedAndKey
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "file playback speed/key tab")

        // 6. Non-displacing notice and error overlays (individual, simultaneous stack, detail popover, and dismissal).
        viewModel.selectInputMode(.liveCapture)
        liveBackend.setStartError(.noDefaultOutputDevice)
        viewModel.start()
        host.layoutAndPump()
        let singleErrorFrame = try #require(host.elementFrame(for: "errorNoticeBanner"))
        let spectrumPlotBaseline = try #require(baseline["spectrumPlotArea"])
        #expect(!singleErrorFrame.intersects(spectrumPlotBaseline))
        try assertMatchesBaseline(baseline, context: "error overlay only")

        // Opening and closing the error detail popover must not shift main layout frames.
        uiState.noticeOverlayState.isErrorDetailPresented = true
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "error detail popover open")
        uiState.noticeOverlayState.isErrorDetailPresented = false
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "error detail popover closed")

        // Trigger a simultaneous status notice + monitor error stack.
        liveBackend.setStartError(nil)
        viewModel.dismissError()
        viewModel.handleOutputDeviceFallback(
            unavailableDeviceUID: usbDAC.uid,
            fallbackDevice: builtInSpeakers
        )
        monitorBackend.setStartError(.noDefaultInputDevice)
        await inputMonitor.startMonitoringAsync()
        #expect(inputMonitor.errorMessage != nil)
        host.layoutAndPump()
        let stackedNoticeFrame = try #require(host.elementFrame(for: "statusNoticeBanner"))
        let stackedErrorFrame = try #require(host.elementFrame(for: "errorNoticeBanner"))
        // Error sits below status notice with overlayStackSpacing (8 pt), and neither overlaps the spectrum plot.
        #expect(stackedNoticeFrame.maxY + DesignTokens.Layout.overlayStackSpacing - 1.0 <= stackedErrorFrame.minY)
        #expect(!stackedNoticeFrame.intersects(spectrumPlotBaseline))
        #expect(!stackedErrorFrame.intersects(spectrumPlotBaseline))
        try assertMatchesBaseline(baseline, context: "status notice + error overlay stack")

        monitorBackend.setStartError(nil)
        viewModel.dismissStatusNotice()
        viewModel.dismissError()
        inputMonitor.dismissError()
        host.layoutAndPump()
        #expect(host.elementFrame(for: "statusNoticeBanner") == nil)
        #expect(host.elementFrame(for: "errorNoticeBanner") == nil)
        try assertMatchesBaseline(baseline, context: "overlays dismissed")

        // 7. Window resize intentionally grows spectrum area while keeping dock height fixed,
        // and subsequent state transitions stay invariant at the resized dimensions.
        let expandedSize = CGSize(width: 1_080, height: 780)
        host.resize(to: expandedSize)
        host.layoutAndPump()
        let expandedBaseline = try captureBaseline()
        let defaultSpectrumHeight = try #require(baseline["spectrumSection"]?.height)
        let expandedSpectrumHeight = try #require(expandedBaseline["spectrumSection"]?.height)
        #expect(expandedSpectrumHeight >= defaultSpectrumHeight + 90.0)
        #expect(abs((expandedBaseline["sourceDockSection"]?.height ?? 0) - DesignTokens.Layout.sourceDockHeight) <= 1.0)

        viewModel.selectInputMode(.filePlayback)
        uiState.selectedInspectorTab = .inputMonitor
        host.layoutAndPump()
        try assertMatchesBaseline(expandedBaseline, context: "expanded window mode + tab switch")

        // Returning to default size restores the exact default baseline.
        viewModel.selectInputMode(.liveCapture)
        uiState.selectedInspectorTab = .spatialDSP
        host.resize(to: defaultSize)
        host.layoutAndPump()
        try assertMatchesBaseline(baseline, context: "restored default size")
    }

    @Test("Update-available floating notice overlay stays non-displacing and preserves layout frames")
    func updateAvailableOverlayPreservesLayoutFrames() async throws {
        try await PhaslitL10n.withLanguage(.en) {
            #expect(PhaslitL10n.currentLanguage == .en)
            let trackedIDs = [
                "headerSection",
                "headerBrand",
                "headerInputModePicker",
                "headerStatusBadge",
                "headerSettingsButton",
                "spectrumSection",
                "spectrumHeader",
                "spectrumPlotArea",
                "sourceDockSection",
                "inspectorTabBar",
                "footerSection",
            ]
            let availableUpdate = AvailableAppUpdate(
                version: StableSemanticVersion(major: 0, minor: 12, patch: 0),
                tagName: "v0.12.0",
                releasePageURL: try #require(
                    URL(string: "https://github.com/shota-kamezawa/phaslit/releases/tag/v0.12.0")
                )
            )
            let updateViewModel = PhaslitViewModel(
                engine: ProcessTapAudioEngine(backend: LayoutTestLiveBackend()),
                fileEngine: AudioFilePlaybackEngine(backend: LayoutTestFileBackend()),
                parameterStore: SpatialParameterStore(),
                settingsStore: InMemorySettingsStore(),
                processFetcher: { [] },
                observerStarter: { _ in {} },
                updateChecker: StubLayoutUpdateChecker(result: .updateAvailable(availableUpdate)),
                currentAppVersionString: "0.10.0"
            )
            let updateHost = LayoutContentViewHost(
                viewModel: updateViewModel,
                uiState: MainWindowUIState(),
                size: CGSize(
                    width: MainWindowLayoutMetrics.defaultWidth,
                    height: MainWindowLayoutMetrics.defaultHeight
                )
            )
            defer {
                updateViewModel.shutdown()
                updateHost.tearDown()
            }
            updateHost.layoutAndPump()

            var baseline: [String: CGRect] = [:]
            for id in trackedIDs {
                let frame = try #require(updateHost.elementFrame(for: id), "Missing baseline frame for \(id)")
                baseline[id] = frame
            }

            updateViewModel.checkForUpdates(isUserInitiated: false)
            for _ in 0..<50 {
                if updateViewModel.availableUpdate != nil {
                    break
                }
                await Task.yield()
            }
            #expect(updateViewModel.availableUpdate != nil)
            updateHost.layoutAndPump()

            let updateBannerFrame = try #require(updateHost.elementFrame(for: "updateNoticeBanner"))
            let spectrumPlotFrame = try #require(baseline["spectrumPlotArea"])
            #expect(!updateBannerFrame.intersects(spectrumPlotFrame))
            for (id, expectedFrame) in baseline {
                let actualFrame = try #require(updateHost.elementFrame(for: id), "Missing frame for \(id)")
                assertFramesMatch(actualFrame, expectedFrame, context: "update notice shown [\(id)]")
            }

            updateViewModel.dismissUpdateNotice()
            updateHost.layoutAndPump()
            #expect(updateHost.elementFrame(for: "updateNoticeBanner") == nil)
            for (id, expectedFrame) in baseline {
                let actualFrame = try #require(updateHost.elementFrame(for: id), "Missing frame for \(id)")
                assertFramesMatch(actualFrame, expectedFrame, context: "update notice dismissed [\(id)]")
            }
        }
    }

    @Test("ContentView auto-dismisses status notices, preserves errors, and announces overlay updates via VoiceOver")
    func contentViewOverlayAutoDismissAndVoiceOverAnnouncements() async throws {
        try await PhaslitL10n.withLanguage(.en) {
            #expect(PhaslitL10n.currentLanguage == .en)
            try await runContentViewOverlayAutoDismissAndVoiceOverAnnouncements()
        }
    }

    private func runContentViewOverlayAutoDismissAndVoiceOverAnnouncements() async throws {
        let builtInSpeakers = AudioOutputDevice(
            id: 10,
            uid: "builtin-speakers",
            name: "MacBook Pro スピーカー",
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .builtIn,
            isDefault: true
        )
        let usbDAC = AudioOutputDevice(
            id: 20,
            uid: "usb-dac",
            name: "USB DAC",
            outputChannelCount: 2,
            sampleRate: 96_000,
            transportType: .usb,
            isDefault: false
        )
        let builtInMic = AudioInputDevice(
            id: 100,
            uid: "builtin-mic",
            name: "MacBook Pro マイク",
            inputChannelCount: 1,
            sampleRate: 48_000,
            transportType: .builtIn,
            isDefault: true
        )
        let liveBackend = LayoutTestLiveBackend()
        let monitorBackend = LayoutTestMonitorBackend()
        let monitorEngine = InputMonitorAudioEngine(
            backend: monitorBackend,
            permissionChecker: LayoutTestMicPermissionChecker(),
            deviceCatalog: LayoutTestInputDeviceCatalog(devices: [builtInMic], defaultDevice: builtInMic),
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0
        )
        let inputMonitor = InputMonitorViewModel(
            engine: monitorEngine,
            deviceObserverFactory: NoOpAudioInputDeviceObserverFactory(),
            outputDeviceProvider: { builtInSpeakers }
        )
        let outputCatalog = LayoutTestOutputDeviceCatalog(
            devices: [builtInSpeakers, usbDAC],
            defaultDevice: builtInSpeakers
        )
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: LayoutTestFileBackend()),
            parameterStore: SpatialParameterStore(),
            processFetcher: { [] },
            observerStarter: { _ in {} },
            outputDeviceCatalog: outputCatalog,
            inputMonitor: inputMonitor
        )
        inputMonitor.refreshInputDevices()
        var announcements: [(message: String, priority: FloatingNoticeAnnouncementPriority)] = []
        let overlayState = FloatingNoticeOverlayUIState(
            autoDismissDuration: 0.2,
            announcementPoster: { message, priority in
                announcements.append((message: message, priority: priority))
            }
        )
        let uiState = MainWindowUIState(noticeOverlayState: overlayState)
        let host = LayoutContentViewHost(
            viewModel: viewModel,
            uiState: uiState,
            size: CGSize(
                width: MainWindowLayoutMetrics.defaultWidth,
                height: MainWindowLayoutMetrics.defaultHeight
            )
        )
        defer {
            viewModel.shutdown()
            host.tearDown()
        }

        host.layoutAndPump()
        let baselineSpectrum = try #require(host.elementFrame(for: "spectrumSection"))

        // 1. Trigger a transient fallback notice -> announced at default priority and auto-dismissed.
        viewModel.selectOutputDevice(.device(uid: usbDAC.uid))
        viewModel.handleOutputDeviceFallback(
            unavailableDeviceUID: usbDAC.uid,
            fallbackDevice: builtInSpeakers
        )
        #expect(viewModel.statusNotice != nil)
        host.layoutAndPump(duration: 0.03)
        #expect(announcements.count == 1)
        #expect(announcements[0].priority == .default)
        assertFramesMatch(try #require(host.elementFrame(for: "spectrumSection")), baselineSpectrum)

        let autoDismissed = host.pumpRunLoop(timeout: 2.0) {
            viewModel.statusNotice == nil
        }
        #expect(autoDismissed)
        host.layoutAndPump(duration: 0.04)
        #expect(host.elementFrame(for: "statusNoticeBanner") == nil)
        assertFramesMatch(try #require(host.elementFrame(for: "spectrumSection")), baselineSpectrum)

        // 2. Trigger an error -> announced at high priority and remains visible without auto-dismiss.
        liveBackend.setStartError(.noDefaultOutputDevice)
        viewModel.start()
        #expect(viewModel.errorMessage != nil)
        host.layoutAndPump(duration: 0.28)
        #expect(announcements.count == 2)
        #expect(announcements[1].priority == .high)
        #expect(viewModel.errorMessage != nil)
        #expect(host.elementFrame(for: "errorNoticeBanner") != nil)
        assertFramesMatch(try #require(host.elementFrame(for: "spectrumSection")), baselineSpectrum)

        // 3. Clearing the error automatically closes any open detail popover.
        overlayState.isErrorDetailPresented = true
        host.layoutAndPump(duration: 0.04)
        viewModel.dismissError()
        host.layoutAndPump(duration: 0.04)
        #expect(!overlayState.isErrorDetailPresented)
        #expect(host.elementFrame(for: "errorNoticeBanner") == nil)
        assertFramesMatch(try #require(host.elementFrame(for: "spectrumSection")), baselineSpectrum)

        // 4. Dismissing a hovered notice resets hover pause state so the same notice re-announces and auto-dismisses.
        viewModel.selectOutputDevice(.device(uid: usbDAC.uid))
        viewModel.handleOutputDeviceFallback(
            unavailableDeviceUID: usbDAC.uid,
            fallbackDevice: builtInSpeakers
        )
        host.layoutAndPump(duration: 0.03)
        let countBeforeHoveredDismiss = announcements.count
        overlayState.setNoticeHovered(true)
        #expect(overlayState.isNoticeHovered)
        viewModel.dismissStatusNotice()
        host.layoutAndPump(duration: 0.04)
        #expect(!overlayState.isNoticeHovered)
        #expect(!overlayState.isNoticeAccessibilityFocused)
        #expect(host.elementFrame(for: "statusNoticeBanner") == nil)

        viewModel.selectOutputDevice(.device(uid: usbDAC.uid))
        viewModel.handleOutputDeviceFallback(
            unavailableDeviceUID: usbDAC.uid,
            fallbackDevice: builtInSpeakers
        )
        host.layoutAndPump(duration: 0.03)
        #expect(announcements.count == countBeforeHoveredDismiss + 1)
        #expect(announcements.last?.priority == .default)
        let reAutoDismissed = host.pumpRunLoop(timeout: 2.0) {
            viewModel.statusNotice == nil
        }
        #expect(reAutoDismissed)
        assertFramesMatch(try #require(host.elementFrame(for: "spectrumSection")), baselineSpectrum)

        // 5. Succeeding on the same action clears the active error and closes any open detail popover.
        liveBackend.setStartError(.noDefaultOutputDevice)
        viewModel.start()
        host.layoutAndPump(duration: 0.03)
        overlayState.isErrorDetailPresented = true
        host.layoutAndPump(duration: 0.03)
        liveBackend.setStartError(nil)
        viewModel.start()
        host.layoutAndPump(duration: 0.04)
        #expect(viewModel.errorMessage == nil)
        #expect(!overlayState.isErrorDetailPresented)
        #expect(host.elementFrame(for: "errorNoticeBanner") == nil)
        assertFramesMatch(try #require(host.elementFrame(for: "spectrumSection")), baselineSpectrum)
        viewModel.stop()
        host.layoutAndPump(duration: 0.03)

        // 6. Narrow single-column viewport stacks notice above error within horizontal bounds.
        let narrowSize = CGSize(
            width: MainWindowLayoutMetrics.minWidth,
            height: MainWindowLayoutMetrics.minHeight
        )
        host.resize(to: narrowSize)
        host.layoutAndPump(duration: 0.04)
        overlayState.setNoticeHovered(true)
        viewModel.selectOutputDevice(.device(uid: usbDAC.uid))
        viewModel.handleOutputDeviceFallback(
            unavailableDeviceUID: usbDAC.uid,
            fallbackDevice: builtInSpeakers
        )
        monitorBackend.setStartError(.noDefaultInputDevice)
        await inputMonitor.startMonitoringAsync()
        host.layoutAndPump(duration: 0.04)
        let narrowNoticeFrame = try #require(host.elementFrame(for: "statusNoticeBanner"))
        let narrowErrorFrame = try #require(host.elementFrame(for: "errorNoticeBanner"))
        let maxNarrowOverlayWidth = MainWindowLayoutMetrics.minWidth - DesignTokens.Spacing.md * 2 + 1.0
        #expect(narrowNoticeFrame.width <= maxNarrowOverlayWidth)
        #expect(narrowErrorFrame.width <= maxNarrowOverlayWidth)
        #expect(narrowNoticeFrame.maxY + DesignTokens.Layout.overlayStackSpacing - 1.0 <= narrowErrorFrame.minY)
        monitorBackend.setStartError(nil)
        inputMonitor.dismissError()
        viewModel.dismissStatusNotice()
    }

    @Test("Permission guidance handles failed System Settings launch without shifting layout frames")
    func permissionGuidanceSettingsFailurePreservesLayout() async throws {
        try await PhaslitL10n.withLanguage(.en) {
            #expect(PhaslitL10n.currentLanguage == .en)
            try await runPermissionGuidanceSettingsFailurePreservesLayout()
        }
    }

    private func runPermissionGuidanceSettingsFailurePreservesLayout() async throws {
        let builtInSpeakers = AudioOutputDevice(
            id: 10,
            uid: "builtin-speakers",
            name: "MacBook Pro スピーカー",
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .builtIn,
            isDefault: true
        )
        let builtInMic = AudioInputDevice(
            id: 100,
            uid: "builtin-mic",
            name: "MacBook Pro マイク",
            inputChannelCount: 1,
            sampleRate: 48_000,
            transportType: .builtIn,
            isDefault: true
        )
        let liveBackend = LayoutTestLiveBackend()
        let micPermissionChecker = LayoutTestMicPermissionChecker()
        let monitorEngine = InputMonitorAudioEngine(
            backend: LayoutTestMonitorBackend(),
            permissionChecker: micPermissionChecker,
            deviceCatalog: LayoutTestInputDeviceCatalog(devices: [builtInMic], defaultDevice: builtInMic),
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0
        )
        let inputMonitor = InputMonitorViewModel(
            engine: monitorEngine,
            deviceObserverFactory: NoOpAudioInputDeviceObserverFactory(),
            outputDeviceProvider: { builtInSpeakers },
            urlOpener: { _ in false }
        )
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: LayoutTestFileBackend()),
            parameterStore: SpatialParameterStore(),
            processFetcher: { [] },
            observerStarter: { _ in {} },
            urlOpener: { _ in false },
            outputDeviceCatalog: LayoutTestOutputDeviceCatalog(
                devices: [builtInSpeakers],
                defaultDevice: builtInSpeakers
            ),
            inputMonitor: inputMonitor
        )
        inputMonitor.refreshInputDevices()
        let uiState = MainWindowUIState(
            noticeOverlayState: FloatingNoticeOverlayUIState(announcementPoster: { _, _ in })
        )
        let host = LayoutContentViewHost(
            viewModel: viewModel,
            uiState: uiState,
            size: CGSize(
                width: MainWindowLayoutMetrics.defaultWidth,
                height: MainWindowLayoutMetrics.defaultHeight
            )
        )
        defer {
            viewModel.shutdown()
            host.tearDown()
        }

        host.layoutAndPump()
        let baselineSpectrum = try #require(host.elementFrame(for: "spectrumSection"))
        let baselineDock = try #require(host.elementFrame(for: "sourceDockSection"))

        // 1. Live capture permission denied + settings URL launch failure stays inside fixed dock.
        liveBackend.setStartError(.permissionDenied(status: nil))
        viewModel.start()
        #expect(viewModel.shouldShowPermissionGuidance)
        #expect(!viewModel.openAudioCaptureSettings())
        #expect(viewModel.errorMessage != nil)
        host.layoutAndPump()
        let liveGuidanceFrame = try #require(host.elementFrame(for: "livePermissionGuidance"))
        assertFramesMatch(liveGuidanceFrame, baselineDock, context: "live guidance with settings error")
        assertFramesMatch(try #require(host.elementFrame(for: "spectrumSection")), baselineSpectrum)
        #expect(!liveGuidanceFrame.intersects(baselineSpectrum))

        liveBackend.setStartError(nil)
        viewModel.retryAfterPermissionGrant()
        host.layoutAndPump()
        #expect(!viewModel.shouldShowPermissionGuidance)
        #expect(host.elementFrame(for: "livePermissionGuidance") == nil)
        assertFramesMatch(try #require(host.elementFrame(for: "spectrumSection")), baselineSpectrum)
        viewModel.stop()
        host.layoutAndPump()

        // 2. Microphone permission denied + settings URL launch failure stays inside Input Monitor tab.
        uiState.selectedInspectorTab = .inputMonitor
        host.layoutAndPump()
        let monitorHeaderBaseline = try #require(host.elementFrame(for: "inputMonitorHeader"))

        micPermissionChecker.setStatus(.denied)
        await inputMonitor.startMonitoringAsync()
        #expect(inputMonitor.shouldShowPermissionGuidance)
        #expect(!inputMonitor.openMicrophoneSettings())
        #expect(inputMonitor.errorMessage != nil)
        host.layoutAndPump()
        let micGuidanceFrame = try #require(host.elementFrame(for: "inputMonitorPermissionGuidance"))
        #expect(!micGuidanceFrame.intersects(baselineSpectrum))
        assertFramesMatch(try #require(host.elementFrame(for: "spectrumSection")), baselineSpectrum)
        assertFramesMatch(
            try #require(host.elementFrame(for: "inputMonitorHeader")),
            monitorHeaderBaseline,
            context: "inputMonitorHeader with settings error"
        )

        micPermissionChecker.setStatus(.authorized)
        inputMonitor.retryAfterPermissionGrant()
        let deadline = Date().addingTimeInterval(0.5)
        while (inputMonitor.shouldShowPermissionGuidance || !inputMonitor.isRunning) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!inputMonitor.shouldShowPermissionGuidance && inputMonitor.isRunning)
        host.layoutAndPump()
        #expect(host.elementFrame(for: "inputMonitorPermissionGuidance") == nil)
        assertFramesMatch(try #require(host.elementFrame(for: "spectrumSection")), baselineSpectrum)
        assertFramesMatch(
            try #require(host.elementFrame(for: "inputMonitorHeader")),
            monitorHeaderBaseline,
            context: "inputMonitorHeader after mic recovery"
        )
    }

    private func assertFramesMatch(
        _ actual: CGRect,
        _ expected: CGRect,
        tolerance: CGFloat = 1.0,
        context: String = ""
    ) {
        let label = context.isEmpty ? "" : " [\(context)]"
        #expect(
            abs(actual.minX - expected.minX) <= tolerance, "minX shifted\(label): \(actual.minX) vs \(expected.minX)")
        #expect(
            abs(actual.minY - expected.minY) <= tolerance, "minY shifted\(label): \(actual.minY) vs \(expected.minY)")
        #expect(
            abs(actual.width - expected.width) <= tolerance,
            "width shifted\(label): \(actual.width) vs \(expected.width)")
        #expect(
            abs(actual.height - expected.height) <= tolerance,
            "height shifted\(label): \(actual.height) vs \(expected.height)")
    }
}

@MainActor
private final class FrameRecorder {
    var frames: [String: CGRect] = [:]
}

private struct FrameReportingBox: View {
    let id: String
    let idealHeight: CGFloat
    let recorder: FrameRecorder

    var body: some View {
        GeometryReader { proxy in
            let frame = proxy.frame(in: .named("layout-test-space"))
            Color.clear
                .onAppear {
                    recorder.frames[id] = frame
                }
                .onChange(of: frame) { _, newFrame in
                    recorder.frames[id] = newFrame
                }
        }
        .frame(minHeight: idealHeight, idealHeight: idealHeight, maxHeight: .infinity)
    }
}

@MainActor
private final class GenericViewHost<Content: View> {
    private let window: NSWindow
    private let hostingView: NSHostingView<AnyView>

    init(rootView: Content, size: CGSize) {
        _ = NSApplication.shared
        let wrapped = AnyView(
            rootView
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .coordinateSpace(name: "layout-test-space")
        )
        let hostingView = NSHostingView(rootView: wrapped)
        hostingView.frame = NSRect(origin: .zero, size: size)

        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: size.width, height: size.height),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        window.setContentSize(size)
        window.orderFront(nil)
        window.displayIfNeeded()

        self.hostingView = hostingView
        self.window = window
    }

    func layoutAndPump(duration: TimeInterval = 0.08) {
        hostingView.needsLayout = true
        hostingView.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        hostingView.layoutSubtreeIfNeeded()
    }

    func tearDown() {
        window.contentView = nil
        window.orderOut(nil)
        window.close()
    }
}

@MainActor
@Observable
private final class HostSizeBox {
    var size: CGSize

    init(_ size: CGSize) {
        self.size = size
    }
}

private struct SizedContentViewContainer: View {
    let viewModel: PhaslitViewModel
    let uiState: MainWindowUIState
    let sizeBox: HostSizeBox
    let onFramesChanged: @MainActor ([String: CGRect]) -> Void

    var body: some View {
        ContentView(viewModel: viewModel, uiState: uiState)
            .frame(width: sizeBox.size.width, height: sizeBox.size.height)
            .onPreferenceChange(MainWindowLayoutElementFramesKey.self) { frames in
                onFramesChanged(frames)
            }
    }
}

@MainActor
private final class LayoutContentViewHost {
    private let window: NSWindow
    private let hostingView: NSHostingView<AnyView>
    private let frameRecorder = FrameRecorder()
    private let sizeBox: HostSizeBox

    init(
        viewModel: PhaslitViewModel,
        uiState: MainWindowUIState = MainWindowUIState(),
        size: CGSize
    ) {
        _ = NSApplication.shared
        let recorder = frameRecorder
        let sizeBox = HostSizeBox(size)
        self.sizeBox = sizeBox
        let rootView = AnyView(
            SizedContentViewContainer(
                viewModel: viewModel,
                uiState: uiState,
                sizeBox: sizeBox,
                onFramesChanged: { frames in
                    recorder.frames = frames
                }
            )
        )
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = NSRect(origin: .zero, size: size)

        let window = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: size.width, height: size.height),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        // Prevent the user's real pointer from triggering SwiftUI .onHover pauses during headless tests.
        window.ignoresMouseEvents = true
        window.contentView = hostingView
        window.setContentSize(size)
        window.setFrameOrigin(Self.nonHoveringOrigin(for: window.frame.size))
        window.orderFront(nil)
        window.displayIfNeeded()

        self.hostingView = hostingView
        self.window = window
    }

    private static func nonHoveringOrigin(for windowSize: CGSize) -> NSPoint {
        guard let visibleFrame = NSScreen.main?.visibleFrame else {
            return NSPoint(x: 80, y: 80)
        }
        let mouse = NSEvent.mouseLocation
        let minX = visibleFrame.minX
        let maxX = max(minX, visibleFrame.maxX - windowSize.width)
        let minY = visibleFrame.minY
        let maxY = max(minY, visibleFrame.maxY - windowSize.height)
        let candidates = [
            NSPoint(x: minX, y: minY),
            NSPoint(x: maxX, y: minY),
            NSPoint(x: minX, y: maxY),
            NSPoint(x: maxX, y: maxY),
        ]
        return candidates.max { lhs, rhs in
            distanceSquaredFromMouseToBottomRightOverlay(origin: lhs, windowSize: windowSize, mouse: mouse)
                < distanceSquaredFromMouseToBottomRightOverlay(origin: rhs, windowSize: windowSize, mouse: mouse)
        } ?? NSPoint(x: 80, y: 80)
    }

    private static func distanceSquaredFromMouseToBottomRightOverlay(
        origin: NSPoint,
        windowSize: CGSize,
        mouse: NSPoint
    ) -> CGFloat {
        let overlayRect = NSRect(
            x: origin.x + max(0, windowSize.width - 400),
            y: origin.y,
            width: min(400, windowSize.width),
            height: min(220, windowSize.height)
        )
        let dx = max(overlayRect.minX - mouse.x, 0, mouse.x - overlayRect.maxX)
        let dy = max(overlayRect.minY - mouse.y, 0, mouse.y - overlayRect.maxY)
        return dx * dx + dy * dy
    }

    func resize(to size: CGSize) {
        sizeBox.size = size
        window.setContentSize(size)
        hostingView.frame = NSRect(origin: .zero, size: size)
        hostingView.needsLayout = true
        hostingView.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }

    func layoutAndPump(duration: TimeInterval = 0.08) {
        hostingView.needsLayout = true
        hostingView.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        hostingView.layoutSubtreeIfNeeded()
    }

    @discardableResult
    func pumpRunLoop(timeout: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    func allScrollViews() -> [NSScrollView] {
        var result: [NSScrollView] = []
        Self.collectScrollViews(in: hostingView, into: &result)
        return result
    }

    func elementFrame(for id: String) -> CGRect? {
        frameRecorder.frames[id]
    }

    func tearDown() {
        window.contentView = nil
        window.orderOut(nil)
        window.close()
    }

    private static func collectScrollViews(in view: NSView, into result: inout [NSScrollView]) {
        if let scrollView = view as? NSScrollView {
            result.append(scrollView)
        }
        for subview in view.subviews {
            collectScrollViews(in: subview, into: &result)
        }
    }
}

private final class LayoutTestLiveSession: AudioPassthroughSession, @unchecked Sendable {
    let outputDevice = AudioOutputDevice(
        id: 10,
        uid: "layout-test-output",
        name: "Studio Monitor",
        sampleRate: 48_000
    )
    private let pitchControlStore: PitchShiftControlStore

    init(pitchControlStore: PitchShiftControlStore = PitchShiftControlStore()) {
        self.pitchControlStore = pitchControlStore
    }

    var latencyMetrics: LiveCaptureLatencyMetrics? {
        let snapshot = pitchControlStore.load()
        return LiveCaptureLatencyMetrics(
            dspLatencySeconds: 2048.0 / 48_000.0,
            audioIOBufferLatencySeconds: 1096.0 / 48_000.0,
            outputDeviceLatencySeconds: 494.0 / 48_000.0,
            sampleRate: 48_000.0,
            fftSize: 2048,
            ioBufferFrameSize: 512,
            isMeasured: true,
            pitchShiftLatencySeconds: 4096.0 / 48_000.0,
            isPitchShiftActive: !snapshot.isBypassed
        )
    }

    func teardown() {}
}

private final class LayoutTestLiveBackend: AudioPassthroughBackend, @unchecked Sendable {
    private let lock = NSLock()
    private let pitchControlStore = PitchShiftControlStore()
    private var pendingStartError: AudioCaptureError?

    var isPitchTransposeEnabled: Bool {
        !pitchControlStore.isBypassed
    }

    var pitchTranspose: PitchTranspose {
        pitchControlStore.transpose
    }

    func setStartError(_ error: AudioCaptureError?) {
        lock.lock()
        pendingStartError = error
        lock.unlock()
    }

    func setPitchTransposeEnabled(_ enabled: Bool) {
        pitchControlStore.setBypassed(!enabled)
    }

    func setPitchTranspose(_ transpose: PitchTranspose) {
        pitchControlStore.store(transpose)
    }

    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
        lock.lock()
        let error = pendingStartError
        lock.unlock()
        if let error {
            throw error
        }
        return LayoutTestLiveSession(pitchControlStore: pitchControlStore)
    }
}

private final class LayoutTestFileBackend: AudioFilePlaybackBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var currentState: AudioFilePlaybackState = .idle
    private var currentRate: Float = AudioFilePlaybackSpeed.defaultRate
    private var isCurrentTransposeEnabled = false
    private var currentTranspose: PitchTranspose = .zero
    private var currentLoopRange: AudioFileLoopRange?
    private var eventHandler: (@Sendable (AudioFilePlaybackEvent) -> Void)?

    var state: AudioFilePlaybackState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    var currentTime: TimeInterval {
        12.5
    }

    var playbackRate: Float {
        lock.lock()
        defer { lock.unlock() }
        return currentRate
    }

    var isPitchTransposeEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isCurrentTransposeEnabled
    }

    var pitchTranspose: PitchTranspose {
        lock.lock()
        defer { lock.unlock() }
        return currentTranspose
    }

    var loopRange: AudioFileLoopRange? {
        lock.lock()
        defer { lock.unlock() }
        return currentLoopRange
    }

    var latencyMetrics: FilePlaybackLatencyMetrics? {
        lock.lock()
        let playing = currentState.isPlaying
        let rate = currentRate
        let transposeEnabled = isCurrentTransposeEnabled
        lock.unlock()
        guard playing else {
            return nil
        }
        let bypassed = AudioFilePlaybackSpeed.isDefault(rate) && !transposeEnabled
        return AudioLatencyCalculator.filePlaybackMetrics(
            fftSize: 2048,
            sampleRate: 48_000.0,
            dspLatencySeconds: 2048.0 / 48_000.0,
            timePitchLatencySeconds: bypassed ? 0.0 : 0.09,
            isTimePitchBypassed: bypassed,
            outputPresentationLatencySeconds: 0.005
        )
    }

    func setEventHandler(_ handler: (@Sendable (AudioFilePlaybackEvent) -> Void)?) {
        lock.lock()
        eventHandler = handler
        lock.unlock()
    }

    func loadFile(at url: URL) throws -> AudioFileMetadata {
        let metadata = AudioFileMetadata(
            url: url,
            fileName: url.lastPathComponent,
            duration: 180.0,
            sampleRate: 48_000,
            channelCount: 2,
            frameCount: 8_640_000,
            formatLabel: "WAV"
        )
        setState(.stopped(file: metadata))
        return metadata
    }

    func play() throws {
        guard let file = state.loadedFile else {
            throw AudioFilePlaybackError.noFileLoaded
        }
        let device = AudioOutputDevice(id: 20, uid: "layout-file-out", name: "Built-in Speakers", sampleRate: 48_000)
        setState(.playing(file: file, outputDevice: device))
    }

    func pause() {
        if case .playing(let file, _) = state {
            setState(.paused(file: file))
        }
    }

    func stop() {
        if let file = state.loadedFile {
            setState(.stopped(file: file))
        }
    }

    func seek(to time: TimeInterval) throws {}

    func setPlaybackRate(_ rate: Float) {
        lock.lock()
        currentRate = AudioFilePlaybackSpeed.clamped(rate)
        lock.unlock()
    }

    func setPitchTransposeEnabled(_ enabled: Bool) {
        lock.lock()
        isCurrentTransposeEnabled = enabled
        lock.unlock()
    }

    func setPitchTranspose(_ transpose: PitchTranspose) {
        lock.lock()
        currentTranspose = PitchTranspose(semitones: transpose.semitones)
        lock.unlock()
    }

    func setLoopRange(_ range: AudioFileLoopRange?) throws {
        lock.lock()
        currentLoopRange = range
        lock.unlock()
    }

    func releasePlaybackResources() {
        stop()
    }

    func unloadFile() {
        setState(.idle)
    }

    private func setState(_ newState: AudioFilePlaybackState) {
        lock.lock()
        currentState = newState
        let handler = eventHandler
        lock.unlock()
        handler?(.stateChanged(newState))
    }
}

private struct LayoutTestOutputDeviceCatalog: AudioOutputDeviceCataloging {
    let devices: [AudioOutputDevice]
    let defaultDevice: AudioOutputDevice?
    func fetchOutputDevices() throws -> [AudioOutputDevice] { devices }
    func fetchDefaultOutputDevice() throws -> AudioOutputDevice? { defaultDevice }
}

private final class LayoutTestMicPermissionChecker: MicrophonePermissionChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var status: MicrophonePermissionStatus = .authorized

    func setStatus(_ newStatus: MicrophonePermissionStatus) {
        lock.lock()
        status = newStatus
        lock.unlock()
    }

    func checkStatus() -> MicrophonePermissionStatus {
        lock.lock()
        defer { lock.unlock() }
        return status
    }

    func requestAccess() async -> MicrophonePermissionStatus {
        checkStatus()
    }

    var systemSettingsURL: URL? { nil }
}

private struct LayoutTestInputDeviceCatalog: AudioInputDeviceCataloging {
    let devices: [AudioInputDevice]
    let defaultDevice: AudioInputDevice?
    func fetchInputDevices() throws -> [AudioInputDevice] { devices }
    func fetchDefaultInputDevice() throws -> AudioInputDevice? { defaultDevice }
}

private final class LayoutTestMonitorSession: InputMonitorSession, @unchecked Sendable {
    let inputDevice: AudioInputDevice
    let outputDevice = AudioOutputDevice(id: 10, uid: "builtin-speakers", name: "Speakers", sampleRate: 48_000)
    let requestedBufferSize: InputMonitorBufferSize
    let actualBufferFrameSize: UInt32
    let isAggregateDevice = false
    let levelSnapshot: InputMonitorLevelSnapshot = .silent
    let latencyMetrics: InputMonitorLatencyMetrics? = InputMonitorLatencyMetrics(
        inputDeviceLatencySeconds: 0.003,
        audioIOBufferLatencySeconds: 128.0 / 48_000.0,
        outputDeviceLatencySeconds: 0.003,
        sampleRate: 48_000.0,
        ioBufferFrameSize: 128,
        isAggregateDevice: false,
        isMeasured: true
    )

    init(inputDevice: AudioInputDevice, bufferSize: InputMonitorBufferSize) {
        self.inputDevice = inputDevice
        self.requestedBufferSize = bufferSize
        self.actualBufferFrameSize = bufferSize.rawValue
    }

    func teardown() {}
}

private final class LayoutTestMonitorBackend: InputMonitorBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var pendingStartError: AudioCaptureError?

    func setStartError(_ error: AudioCaptureError?) {
        lock.lock()
        pendingStartError = error
        lock.unlock()
    }

    func startSession(
        inputDevice: AudioInputDevice,
        bufferSize: InputMonitorBufferSize,
        controlStore: InputMonitorControlStore
    ) throws -> any InputMonitorSession {
        lock.lock()
        let error = pendingStartError
        lock.unlock()
        if let error {
            throw error
        }
        return LayoutTestMonitorSession(inputDevice: inputDevice, bufferSize: bufferSize)
    }
}

private struct StubLayoutUpdateChecker: AppUpdateChecking {
    let result: AppUpdateCheckResult

    func checkForUpdates(currentVersionString: String) async throws -> AppUpdateCheckResult {
        result
    }
}
