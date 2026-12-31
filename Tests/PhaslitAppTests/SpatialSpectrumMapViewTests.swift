import AppKit
import Foundation
import PhaslitApplication
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitFilePlayback
import PhaslitLiveCapture
import PhaslitLocalization
import SwiftUI
import Testing

@testable import PhaslitApp

@Suite("SpatialSpectrumMapView Tests", .serialized)
@MainActor
struct SpatialSpectrumMapViewTests {
    @Test("Continuously pulls latest spectrum frames without parameter changes while rendering is active")
    func continuousRefreshWhileActive() {
        let buffer = SpatialSpectrumBuffer()
        let renderCache = SpectrumRenderCache(configuration: buffer.configuration)
        let host = SpectrumMapTestHost(
            buffer: buffer,
            renderCache: renderCache,
            isRenderingActive: true,
            operationalStatus: .active
        )
        defer { host.tearDown() }

        // Publish an initial frame and wait for the initial draw pass.
        Self.publishFrame(to: buffer, level: 0.4)
        let gotInitialFrame = host.pumpRunLoop(timeout: 1.0) {
            renderCache.snapshot.frameSequence >= 1
        }
        #expect(gotInitialFrame)
        let sequenceAfterInitialDraw = renderCache.snapshot.frameSequence
        let initialRenderDate = renderCache.lastRenderDate

        // Publish subsequent frames without mutating any DSP parameters.
        var lastPublishedSequence: UInt64 = 1
        var distinctConsumedSequences: Set<UInt64> = [sequenceAfterInitialDraw]
        for step in 1...8 {
            let level = Float(step) * 0.1
            Self.publishFrame(to: buffer, level: level)
            lastPublishedSequence = UInt64(step + 1)
            let consumed = host.pumpRunLoop(timeout: 0.5) {
                renderCache.snapshot.frameSequence == lastPublishedSequence
            }
            #expect(consumed)
            distinctConsumedSequences.insert(renderCache.snapshot.frameSequence)
        }

        // The 30 fps TimelineView must repeatedly redraw the Canvas and pull new frames.
        #expect(distinctConsumedSequences.count >= 5)
        #expect(renderCache.snapshot.frameSequence == lastPublishedSequence)
        if let initialRenderDate, let latestRenderDate = renderCache.lastRenderDate {
            #expect(latestRenderDate > initialRenderDate)
        } else {
            Issue.record("Expected lastRenderDate to be populated while active")
        }
    }

    @Test("Does not pull spectrum frames when rendering is paused or stopped")
    func pausedWhenInactive() {
        let buffer = SpatialSpectrumBuffer()
        let renderCache = SpectrumRenderCache(configuration: buffer.configuration)
        let host = SpectrumMapTestHost(
            buffer: buffer,
            renderCache: renderCache,
            isRenderingActive: false,
            operationalStatus: .paused
        )
        defer { host.tearDown() }

        Self.publishFrame(to: buffer, level: 0.5)
        host.pumpRunLoop(for: 0.12)

        for _ in 0..<6 {
            Self.publishFrame(to: buffer, level: 0.8)
            host.pumpRunLoop(for: 0.04)
        }

        #expect(renderCache.snapshot.frameSequence == 0)
        #expect(renderCache.lastRenderDate == nil)
    }

    @Test("Pauses redraws when deactivated, clears on stop, and resumes continuous refresh when reactivated")
    func pauseStopAndResumeTransitions() {
        let buffer = SpatialSpectrumBuffer()
        let renderCache = SpectrumRenderCache(configuration: buffer.configuration)
        let host = SpectrumMapTestHost(
            buffer: buffer,
            renderCache: renderCache,
            isRenderingActive: true,
            operationalStatus: .active
        )
        defer { host.tearDown() }

        var publishedSequence: UInt64 = 0

        // Active phase: frames are consumed continuously.
        for _ in 0..<4 {
            Self.publishFrame(to: buffer, level: 0.6)
            publishedSequence += 1
            let consumed = host.pumpRunLoop(timeout: 0.5) {
                renderCache.snapshot.frameSequence == publishedSequence
            }
            #expect(consumed)
        }
        let sequenceBeforePause = renderCache.snapshot.frameSequence
        #expect(sequenceBeforePause == publishedSequence)

        // Pause rendering (simulating window hidden / minimized / playback paused).
        host.update(isRenderingActive: false, operationalStatus: .paused)
        host.pumpRunLoop(for: 0.1)
        let sequenceDuringPause = renderCache.snapshot.frameSequence
        let renderDateAtPause = renderCache.lastRenderDate

        for _ in 0..<5 {
            Self.publishFrame(to: buffer, level: 0.9)
            publishedSequence += 1
            host.pumpRunLoop(for: 0.04)
        }
        #expect(renderCache.snapshot.frameSequence == sequenceDuringPause)
        #expect(renderCache.lastRenderDate == renderDateAtPause)

        // Stopping clears the cached snapshot so stale heatmaps are not retained.
        host.update(isRenderingActive: false, operationalStatus: .stopped)
        let clearedOnStop = host.pumpRunLoop(timeout: 0.5) {
            renderCache.snapshot.isSilent && renderCache.snapshot.frameSequence == 0
        }
        #expect(clearedOnStop)

        // Resume rendering -> latest frames are continuously pulled again.
        host.update(isRenderingActive: true, operationalStatus: .active)
        for _ in 0..<4 {
            Self.publishFrame(to: buffer, level: 0.7)
            publishedSequence += 1
            let consumed = host.pumpRunLoop(timeout: 0.5) {
                renderCache.snapshot.frameSequence == publishedSequence
            }
            #expect(consumed)
        }
        #expect(!renderCache.snapshot.isSilent)
        #expect(renderCache.snapshot.frameSequence == publishedSequence)
    }

    @Test("Reflects live STFT analyzer output continuously without parameter edits")
    func stftAnalyzerFeedsMapContinuously() throws {
        let sampleRate = 48_000.0
        let buffer = SpatialSpectrumBuffer()
        buffer.setConsumerActive(true)
        let renderCache = SpectrumRenderCache(configuration: buffer.configuration)
        let analyzer = SpatialSpectrumAnalyzer(sampleRate: sampleRate, buffer: buffer)
        let processor = SpatialIsolationProcessor(spectrumAnalyzer: analyzer)
        let pipeline = try StereoSTFTPipeline(
            configuration: DSPConfiguration(),
            sampleRate: sampleRate,
            spectralProcessor: processor
        )

        let host = SpectrumMapTestHost(
            buffer: buffer,
            renderCache: renderCache,
            isRenderingActive: true,
            operationalStatus: .active
        )
        defer { host.tearDown() }

        let blockSize = 512
        var inputLeft = [Float](repeating: 0, count: blockSize)
        var inputRight = [Float](repeating: 0, count: blockSize)
        var outputLeft = [Float](repeating: 0, count: blockSize)
        var outputRight = [Float](repeating: 0, count: blockSize)

        var sampleIndex = 0
        var observedSequences: Set<UInt64> = []
        for _ in 0..<12 {
            for i in 0..<blockSize {
                let phase = 2.0 * Double.pi * 1_000.0 * Double(sampleIndex) / sampleRate
                let value = Float(sin(phase)) * 0.5
                inputLeft[i] = value
                inputRight[i] = value
                sampleIndex += 1
            }
            let previousSequence = renderCache.snapshot.frameSequence
            pipeline.process(
                inputLeft: inputLeft,
                inputRight: inputRight,
                outputLeft: &outputLeft,
                outputRight: &outputRight,
                frameCount: blockSize
            )
            _ = host.pumpRunLoop(timeout: 0.2) {
                renderCache.snapshot.frameSequence > previousSequence
            }
            if renderCache.snapshot.frameSequence > 0 {
                observedSequences.insert(renderCache.snapshot.frameSequence)
            }
        }

        #expect(observedSequences.count >= 4)
        #expect(!renderCache.snapshot.isSilent)
    }

    @Test("ContentView updates spectrum map continuously in both live capture and file playback modes")
    func contentViewLiveAndFileModesContinuousRefresh() {
        let buffer = SpatialSpectrumBuffer()
        let store = SpatialParameterStore()
        let liveBackend = SpectrumTestLiveBackend()
        let fileBackend = SpectrumTestFileBackend()
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend),
            parameterStore: store,
            spectrumBuffer: buffer,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )

        let host = ContentViewTestHost(viewModel: viewModel)
        defer {
            viewModel.shutdown()
            host.tearDown()
        }

        let attached = host.pumpRunLoop(timeout: 1.0) {
            viewModel.isVisualizationAttached
        }
        #expect(attached)

        var publishedSequence: UInt64 = 0

        // 1. Live capture mode: continuous updates without touching parameters.
        viewModel.start()
        #expect(viewModel.isSpectrumRenderingActive)
        #expect(buffer.isConsumerActive)

        for _ in 0..<4 {
            Self.publishFrame(to: buffer, level: 0.5)
            publishedSequence += 1
            let consumed = host.pumpRunLoop(timeout: 0.5) {
                viewModel.spectrumRenderCache.snapshot.frameSequence == publishedSequence
            }
            #expect(consumed)
        }

        // Hiding the window stops rendering and analyzer consumption.
        viewModel.setWindowVisible(false)
        #expect(!viewModel.isSpectrumRenderingActive)
        #expect(!buffer.isConsumerActive)
        host.pumpRunLoop(for: 0.08)
        let sequenceWhileHidden = viewModel.spectrumRenderCache.snapshot.frameSequence

        for _ in 0..<3 {
            Self.publishFrame(to: buffer, level: 0.8)
            publishedSequence += 1
            host.pumpRunLoop(for: 0.04)
        }
        #expect(viewModel.spectrumRenderCache.snapshot.frameSequence == sequenceWhileHidden)

        // Restoring window visibility resumes continuous updates.
        viewModel.setWindowVisible(true)
        #expect(viewModel.isSpectrumRenderingActive)
        #expect(buffer.isConsumerActive)
        Self.publishFrame(to: buffer, level: 0.6)
        publishedSequence += 1
        let resumedLive = host.pumpRunLoop(timeout: 0.5) {
            viewModel.spectrumRenderCache.snapshot.frameSequence == publishedSequence
        }
        #expect(resumedLive)

        viewModel.stop()
        let clearedAfterLiveStop = host.pumpRunLoop(timeout: 0.5) {
            viewModel.spectrumRenderCache.snapshot.isSilent
        }
        #expect(clearedAfterLiveStop)

        // 2. File playback mode: continuous updates without touching parameters.
        viewModel.loadAudioFile(at: URL(fileURLWithPath: "/tmp/spectrum-test.wav"))
        viewModel.playFile()
        #expect(viewModel.isSpectrumRenderingActive)
        #expect(buffer.isConsumerActive)

        for _ in 0..<4 {
            Self.publishFrame(to: buffer, level: 0.7)
            publishedSequence += 1
            let consumed = host.pumpRunLoop(timeout: 0.5) {
                viewModel.spectrumRenderCache.snapshot.frameSequence == publishedSequence
            }
            #expect(consumed)
        }

        // Pausing file playback pauses rendering without pulling new frames.
        viewModel.pauseFile()
        #expect(!viewModel.isSpectrumRenderingActive)
        #expect(!buffer.isConsumerActive)
        host.pumpRunLoop(for: 0.08)
        let sequenceWhilePaused = viewModel.spectrumRenderCache.snapshot.frameSequence

        for _ in 0..<3 {
            Self.publishFrame(to: buffer, level: 0.9)
            publishedSequence += 1
            host.pumpRunLoop(for: 0.04)
        }
        #expect(viewModel.spectrumRenderCache.snapshot.frameSequence == sequenceWhilePaused)

        // Stopping file playback clears the cache.
        viewModel.stopFile()
        let clearedAfterFileStop = host.pumpRunLoop(timeout: 0.5) {
            viewModel.spectrumRenderCache.snapshot.isSilent
        }
        #expect(clearedAfterFileStop)
    }

    @Test("Stopped spectrum overlay message matches input mode terminology")
    func stoppedStatusMessageMatchesInputMode() {
        PhaslitL10n.withLanguage(.en) {
            #expect(
                SpatialSpectrumMapView.stoppedStatusMessage(for: .liveCapture)
                    == "Stopped — Press Start to view real-time distribution"
            )
            #expect(
                SpatialSpectrumMapView.stoppedStatusMessage(for: .filePlayback)
                    == "Stopped — Press Play to view real-time distribution"
            )
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(
                SpatialSpectrumMapView.stoppedStatusMessage(for: .liveCapture)
                    == "停止中 — 開始するとリアルタイム分布を表示"
            )
            #expect(
                SpatialSpectrumMapView.stoppedStatusMessage(for: .filePlayback)
                    == "停止中 — 再生するとリアルタイム分布を表示"
            )
        }
    }

    @Test("2D map and 1D curve horizontal axis labels and help texts switch between Space and Motion axes")
    func horizontalAxisLabelsAndHelpTextSwitchByAxis() {
        PhaslitL10n.withLanguage(.en) {
            #expect(SpatialSpectrumMapView.horizontalAxisLabels(for: .space) == ["L", "L50", "C", "R50", "R"])
            #expect(
                SpatialSpectrumMapView.horizontalAxisLabels(for: .motion)
                    == ["Backing", "-0.5", "0", "+0.5", "Lead"]
            )
            #expect(SpatialSpectrumMapView.interactionHelpText(for: .space).contains("Pan"))
            #expect(SpatialSpectrumMapView.interactionHelpText(for: .motion).contains("Motion"))

            #expect(SpatialFieldMeterView.horizontalAxisLabels(for: .space) == ["L", "L50", "C", "R50", "R"])
            #expect(
                SpatialFieldMeterView.horizontalAxisLabels(for: .motion)
                    == ["Backing", "-0.5", "0", "+0.5", "Lead"]
            )
            #expect(SpatialFieldMeterView.interactionHelpText(for: .space).contains("Pan"))
            #expect(SpatialFieldMeterView.interactionHelpText(for: .motion).contains("Motion"))
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(SpatialSpectrumMapView.horizontalAxisLabels(for: .space) == ["L", "L50", "C", "R50", "R"])
            #expect(
                SpatialSpectrumMapView.horizontalAxisLabels(for: .motion)
                    == ["伴奏", "-0.5", "0", "+0.5", "リード"]
            )
            #expect(SpatialSpectrumMapView.interactionHelpText(for: .space).contains("左右位置"))
            #expect(SpatialSpectrumMapView.interactionHelpText(for: .motion).contains("動きの位置"))

            #expect(SpatialFieldMeterView.horizontalAxisLabels(for: .space) == ["L", "L50", "C", "R50", "R"])
            #expect(
                SpatialFieldMeterView.horizontalAxisLabels(for: .motion)
                    == ["伴奏", "-0.5", "0", "+0.5", "リード"]
            )
            #expect(SpatialFieldMeterView.interactionHelpText(for: .space).contains("左右位置"))
            #expect(SpatialFieldMeterView.interactionHelpText(for: .motion).contains("動きの位置"))
        }
    }

    private static func publishFrame(to buffer: SpatialSpectrumBuffer, level: Float) {
        buffer.writeRealtime { cells in
            for index in cells.indices {
                cells[index] = level
            }
            return (sampleRate: 48_000.0, peakNormalizedLevel: level)
        }
    }
}

@MainActor
private final class SpectrumMapTestHost {
    private let buffer: SpatialSpectrumBuffer
    private let renderCache: SpectrumRenderCache
    private let window: NSWindow
    private let hostingView: NSHostingView<SpatialSpectrumMapView>

    init(
        buffer: SpatialSpectrumBuffer,
        renderCache: SpectrumRenderCache,
        isRenderingActive: Bool,
        operationalStatus: OperationalStatus
    ) {
        _ = NSApplication.shared
        self.buffer = buffer
        self.renderCache = renderCache

        let rootView = Self.makeView(
            buffer: buffer,
            renderCache: renderCache,
            isRenderingActive: isRenderingActive,
            operationalStatus: operationalStatus
        )
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = NSRect(x: 0, y: 0, width: 420, height: 220)

        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 420, height: 220),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        window.orderFront(nil)
        window.displayIfNeeded()

        self.hostingView = hostingView
        self.window = window
    }

    func update(isRenderingActive: Bool, operationalStatus: OperationalStatus) {
        hostingView.rootView = Self.makeView(
            buffer: buffer,
            renderCache: renderCache,
            isRenderingActive: isRenderingActive,
            operationalStatus: operationalStatus
        )
    }

    func pumpRunLoop(for duration: TimeInterval) {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    @discardableResult
    func pumpRunLoop(timeout: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    func tearDown() {
        window.contentView = nil
        window.orderOut(nil)
        window.close()
    }

    private static func makeView(
        buffer: SpatialSpectrumBuffer,
        renderCache: SpectrumRenderCache,
        isRenderingActive: Bool,
        operationalStatus: OperationalStatus
    ) -> SpatialSpectrumMapView {
        SpatialSpectrumMapView(
            spectrumBuffer: buffer,
            renderCache: renderCache,
            parameters: SpatialParameters(),
            operationalStatus: operationalStatus,
            isRenderingActive: isRenderingActive,
            onPanChange: { _ in },
            onResetPan: {},
            onVisibilityAttachedChange: { _ in }
        )
    }
}

@MainActor
private final class ContentViewTestHost {
    private let window: NSWindow
    private let hostingView: NSHostingView<ContentView>

    init(viewModel: PhaslitViewModel) {
        _ = NSApplication.shared
        let hostingView = NSHostingView(rootView: ContentView(viewModel: viewModel))
        hostingView.frame = NSRect(x: 0, y: 0, width: 460, height: 720)

        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 460, height: 720),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        window.orderFront(nil)
        window.displayIfNeeded()

        self.hostingView = hostingView
        self.window = window
    }

    func pumpRunLoop(for duration: TimeInterval) {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    @discardableResult
    func pumpRunLoop(timeout: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    func tearDown() {
        window.contentView = nil
        window.orderOut(nil)
        window.close()
    }
}

private final class SpectrumTestLiveSession: AudioPassthroughSession, @unchecked Sendable {
    let outputDevice = AudioOutputDevice(
        id: 1,
        uid: "test-output",
        name: "Test Output",
        sampleRate: 48_000
    )

    func teardown() {}
}

private final class SpectrumTestLiveBackend: AudioPassthroughBackend, @unchecked Sendable {
    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
        SpectrumTestLiveSession()
    }
}

private final class SpectrumTestFileBackend: AudioFilePlaybackBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var currentState: AudioFilePlaybackState = .idle
    private var eventHandler: (@Sendable (AudioFilePlaybackEvent) -> Void)?

    var state: AudioFilePlaybackState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    var currentTime: TimeInterval {
        0
    }

    var playbackRate: Float {
        AudioFilePlaybackSpeed.defaultRate
    }

    var loopRange: AudioFileLoopRange? {
        nil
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
            duration: 60.0,
            sampleRate: 48_000,
            channelCount: 2,
            frameCount: 2_880_000,
            formatLabel: "WAV"
        )
        setState(.stopped(file: metadata))
        return metadata
    }

    func play() throws {
        guard let file = state.loadedFile else {
            throw AudioFilePlaybackError.noFileLoaded
        }
        let device = AudioOutputDevice(id: 2, uid: "test-file-out", name: "Test Monitor", sampleRate: 48_000)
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

    func setPlaybackRate(_ rate: Float) {}

    func setLoopRange(_ range: AudioFileLoopRange?) throws {}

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
