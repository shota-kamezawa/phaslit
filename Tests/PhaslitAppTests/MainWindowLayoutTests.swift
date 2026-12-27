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

    @Test("Default window size fits all primary controls without vertical scrolling across modes and tabs")
    func defaultWindowFitsWithoutVerticalScrolling() throws {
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
    }

    @Test("Window resize between two-column and single-column preserves spectrum attachment and avoids clipping")
    func resizeAndModeTransitionsPreserveSpectrumAttachment() {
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

    private func assertFramesMatch(_ actual: CGRect, _ expected: CGRect, tolerance: CGFloat = 1.0) {
        #expect(abs(actual.minX - expected.minX) <= tolerance)
        #expect(abs(actual.minY - expected.minY) <= tolerance)
        #expect(abs(actual.width - expected.width) <= tolerance)
        #expect(abs(actual.height - expected.height) <= tolerance)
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
        window.contentView = hostingView
        window.setContentSize(size)
        window.orderFront(nil)
        window.displayIfNeeded()

        self.hostingView = hostingView
        self.window = window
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
    private let pitchControlStore = PitchShiftControlStore()

    var isPitchTransposeEnabled: Bool {
        !pitchControlStore.isBypassed
    }

    var pitchTranspose: PitchTranspose {
        pitchControlStore.transpose
    }

    func setPitchTransposeEnabled(_ enabled: Bool) {
        pitchControlStore.setBypassed(!enabled)
    }

    func setPitchTranspose(_ transpose: PitchTranspose) {
        pitchControlStore.store(transpose)
    }

    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
        LayoutTestLiveSession(pitchControlStore: pitchControlStore)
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

private struct LayoutTestMicPermissionChecker: MicrophonePermissionChecking {
    func checkStatus() -> MicrophonePermissionStatus { .authorized }
    func requestAccess() async -> MicrophonePermissionStatus { .authorized }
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
    let latencyMetrics: InputMonitorLatencyMetrics? = nil

    init(inputDevice: AudioInputDevice, bufferSize: InputMonitorBufferSize) {
        self.inputDevice = inputDevice
        self.requestedBufferSize = bufferSize
        self.actualBufferFrameSize = bufferSize.rawValue
    }

    func teardown() {}
}

private final class LayoutTestMonitorBackend: InputMonitorBackend, @unchecked Sendable {
    func startSession(
        inputDevice: AudioInputDevice,
        bufferSize: InputMonitorBufferSize,
        controlStore: InputMonitorControlStore
    ) throws -> any InputMonitorSession {
        LayoutTestMonitorSession(inputDevice: inputDevice, bufferSize: bufferSize)
    }
}
