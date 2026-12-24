import AppKit
import Foundation
import PhaslitApplication
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitFilePlayback
import PhaslitLiveCapture
import SwiftUI
import Testing

@testable import PhaslitApp

@Suite("README Screenshot Generator Tests", .serialized)
@MainActor
struct ReadmeScreenshotGeneratorTests {
    nonisolated private static let outputDirectoryEnvKey = "PHASLIT_SCREENSHOT_OUTPUT_DIR"
    private static let expectedPixelWidth = Int(MainWindowLayoutMetrics.defaultWidth) * 2
    private static let expectedPixelHeight = Int(MainWindowLayoutMetrics.defaultHeight) * 2
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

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
        "Renders deterministic offscreen ContentView PNGs and exports when output directory is set",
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

        for scene in Self.allScenes {
            let pngData = try renderScene(scene)
            try assertValidScreenshotPNG(pngData, sceneName: scene.fileName)

            let destination = outputDirectoryURL.appendingPathComponent(scene.fileName)
            try pngData.write(to: destination, options: .atomic)
        }
    }

    // MARK: - Scene Rendering

    private func renderScene(_ scene: ScreenshotScene) throws -> Data {
        let buffer = SpatialSpectrumBuffer()
        let store = SpatialParameterStore()
        let liveBackend = ScreenshotLiveBackend()
        let fileBackend = ScreenshotFileBackend()
        let sampleProcesses = [
            AudioProcess(
                id: 101,
                pid: 4201,
                bundleID: "com.example.audio-player",
                name: "Audio Player",
                isRunning: true,
                isRunningOutput: true
            ),
            AudioProcess(
                id: 102,
                pid: 4202,
                bundleID: "com.example.daw-studio",
                name: "Studio DAW",
                isRunning: true,
                isRunningOutput: false
            ),
        ]

        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend),
            parameterStore: store,
            spectrumBuffer: buffer,
            settingsStore: InMemorySettingsStore(),
            restorePersistedParameters: false,
            processFetcher: { sampleProcesses },
            observerStarter: { _ in {} },
            permissionChecker: ScreenshotPermissionChecker()
        )
        defer {
            viewModel.shutdown()
        }

        configureViewModel(viewModel, for: scene.mode)

        let host = ScreenshotRenderHost(
            viewModel: viewModel,
            appearanceName: scene.appearanceName,
            size: CGSize(
                width: MainWindowLayoutMetrics.defaultWidth,
                height: MainWindowLayoutMetrics.defaultHeight
            )
        )
        defer {
            host.tearDown()
        }

        // Populate synthetic 2D stereo spectrum and keep window visibility active for rendering.
        publishSyntheticStereoSpectrum(to: buffer)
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

        // Ensure the latest synthetic frame is present immediately prior to capture.
        publishSyntheticStereoSpectrum(to: buffer)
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
            viewModel.isFrequencyFilterExpanded = true
            viewModel.start()

        case .filePlayback:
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
        }
    }

    /// Writes a deterministic, musically structured 2D stereo spectrum frame:
    /// center kick/bass + lead vocal, left/right guitars, and wide high-frequency ambience.
    private func publishSyntheticStereoSpectrum(to buffer: SpatialSpectrumBuffer) {
        let config = buffer.configuration
        let cols = config.panColumns
        let bands = config.frequencyBands

        buffer.writeRealtime { cells in
            var peak: Float = 0.0

            for band in 0..<bands {
                let freqHz = config.bandFrequencyBounds(for: band).centerHz
                let logFreq = log10(Double(max(freqHz, 20.0)))

                for col in 0..<cols {
                    let pan = Double(config.pan(forColumn: col))

                    // Center kick & bass body (~45 - 160 Hz)
                    let bassEnergy =
                        0.88
                        * Self.gaussian(x: pan, mean: 0.0, sigma: 0.16)
                        * Self.gaussian(x: logFreq, mean: log10(82.0), sigma: 0.24)

                    // Center lead vocal fundamental + formants (~260 Hz - 3.6 kHz)
                    let vocalMain =
                        0.96
                        * Self.gaussian(x: pan, mean: 0.0, sigma: 0.13)
                        * Self.gaussian(x: logFreq, mean: log10(920.0), sigma: 0.34)
                    let vocalPresence =
                        0.74
                        * Self.gaussian(x: pan, mean: 0.0, sigma: 0.15)
                        * Self.gaussian(x: logFreq, mean: log10(2_400.0), sigma: 0.22)

                    // Left rhythm guitar (~180 Hz - 3.8 kHz, pan ~ -0.78)
                    let leftGuitar =
                        0.90
                        * Self.gaussian(x: pan, mean: -0.78, sigma: 0.18)
                        * Self.gaussian(x: logFreq, mean: log10(780.0), sigma: 0.36)

                    // Right guitar / keys (~240 Hz - 4.5 kHz, pan ~ +0.76)
                    let rightGuitar =
                        0.85
                        * Self.gaussian(x: pan, mean: 0.76, sigma: 0.19)
                        * Self.gaussian(x: logFreq, mean: log10(1_050.0), sigma: 0.35)

                    // Wide stereo cymbals & room air (~5.5 - 15 kHz)
                    let highShimmer =
                        0.46
                        * (Self.gaussian(x: pan, mean: -0.58, sigma: 0.34)
                            + Self.gaussian(x: pan, mean: 0.58, sigma: 0.34))
                        * Self.gaussian(x: logFreq, mean: log10(8_500.0), sigma: 0.28)

                    // Subtle midrange stereo glue
                    let stereoBed =
                        0.22
                        * Self.gaussian(x: pan, mean: 0.0, sigma: 0.72)
                        * Self.gaussian(x: logFreq, mean: log10(420.0), sigma: 0.45)

                    let combined = min(
                        max(
                            Float(
                                max(
                                    bassEnergy,
                                    vocalMain,
                                    vocalPresence,
                                    leftGuitar,
                                    rightGuitar,
                                    highShimmer
                                ) + stereoBed * 0.35
                            ),
                            0.0
                        ),
                        1.0
                    )
                    cells[band * cols + col] = combined
                    if combined > peak {
                        peak = combined
                    }
                }
            }

            return (sampleRate: 48_000.0, peakNormalizedLevel: peak)
        }
    }

    private static func gaussian(x: Double, mean: Double, sigma: Double) -> Double {
        let delta = (x - mean) / max(1e-6, sigma)
        return exp(-0.5 * delta * delta)
    }

    // MARK: - Verification Helpers

    private func assertValidScreenshotPNG(_ data: Data, sceneName: String) throws {
        #expect(data.count > 1_024, "Expected non-trivial PNG payload for \(sceneName)")

        let header = [UInt8](data.prefix(Self.pngSignature.count))
        #expect(header == Self.pngSignature, "Invalid PNG signature for \(sceneName)")

        guard let rep = NSBitmapImageRep(data: data) else {
            Issue.record("Failed to decode NSBitmapImageRep from PNG for \(sceneName)")
            return
        }

        #expect(
            rep.pixelsWide == Self.expectedPixelWidth,
            "Unexpected pixel width for \(sceneName): \(rep.pixelsWide)"
        )
        #expect(
            rep.pixelsHigh == Self.expectedPixelHeight,
            "Unexpected pixel height for \(sceneName): \(rep.pixelsHigh)"
        )

        // Verify the rendered image is not flat / solid-colored.
        var sampledColors: Set<UInt32> = []
        let stepX = max(1, rep.pixelsWide / 24)
        let stepY = max(1, rep.pixelsHigh / 24)
        for y in stride(from: 0, to: rep.pixelsHigh, by: stepY) {
            for x in stride(from: 0, to: rep.pixelsWide, by: stepX) {
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else {
                    continue
                }
                let r = UInt32((color.redComponent * 255.0).rounded()) & 0xFF
                let g = UInt32((color.greenComponent * 255.0).rounded()) & 0xFF
                let b = UInt32((color.blueComponent * 255.0).rounded()) & 0xFF
                sampledColors.insert((r << 16) | (g << 8) | b)
            }
        }
        #expect(
            sampledColors.count >= 12,
            "Expected varied UI colors in rendered screenshot \(sceneName), found \(sampledColors.count)"
        )
    }
}

// MARK: - Offscreen Render Host

@MainActor
private final class ScreenshotRenderHost {
    private let window: NSWindow
    private let hostingView: NSHostingView<AnyView>
    private let size: CGSize
    private let previousAppAppearance: NSAppearance?

    init(viewModel: PhaslitViewModel, appearanceName: NSAppearance.Name, size: CGSize) {
        _ = NSApplication.shared
        self.size = size
        self.previousAppAppearance = NSApp.appearance

        let appearance = NSAppearance(named: appearanceName)
        NSApp.appearance = appearance

        let wrappedView = AnyView(
            ZStack {
                Color(nsColor: .windowBackgroundColor)
                ContentView(viewModel: viewModel)
            }
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, appearanceName == .darkAqua ? .dark : .light)
            .environment(\.controlActiveState, .active)
        )

        let hostingView = NSHostingView(rootView: wrappedView)
        hostingView.frame = NSRect(origin: .zero, size: size)
        hostingView.appearance = appearance

        let window = ActiveAppearanceWindow(
            contentRect: NSRect(x: 80, y: 80, width: size.width, height: size.height),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Phaslit"
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.backgroundColor = .windowBackgroundColor
        window.contentView = hostingView
        window.makeKeyAndOrderFront(nil)
        hostingView.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        self.window = window
        self.hostingView = hostingView
    }

    func pumpRunLoop(for duration: TimeInterval) {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        hostingView.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }

    func capturePNG() throws -> Data {
        hostingView.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        let pixelWidth = Int(size.width) * 2
        let pixelHeight = Int(size.height) * 2

        guard
            let bitmapRep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pixelWidth,
                pixelsHigh: pixelHeight,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
        else {
            throw ScreenshotCaptureError.bitmapAllocationFailed
        }
        bitmapRep.size = size

        hostingView.cacheDisplay(in: hostingView.bounds, to: bitmapRep)

        guard let pngData = bitmapRep.representation(using: .png, properties: [:]) else {
            throw ScreenshotCaptureError.pngEncodingFailed
        }
        return pngData
    }

    func tearDown() {
        window.contentView = nil
        window.orderOut(nil)
        window.close()
        NSApp.appearance = previousAppAppearance
    }
}

private enum ScreenshotCaptureError: Error {
    case bitmapAllocationFailed
    case pngEncodingFailed
}

private final class ActiveAppearanceWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var isKeyWindow: Bool { true }
}

// MARK: - Deterministic Mock Backends

private struct ScreenshotPermissionChecker: AudioCapturePermissionChecking {
    let systemSettingsURL: URL? = nil

    func checkStatus() -> AudioCapturePermissionStatus {
        .granted
    }
}

private final class ScreenshotLiveSession: AudioPassthroughSession, @unchecked Sendable {
    let outputDevice = AudioOutputDevice(
        id: 1,
        uid: "demo-output",
        name: "Studio Headphones",
        sampleRate: 48_000
    )

    let latencyMetrics: LiveCaptureLatencyMetrics? = LiveCaptureLatencyMetrics(
        dspLatencySeconds: 2048.0 / 48_000.0,
        audioIOBufferLatencySeconds: 512.0 / 48_000.0,
        outputDeviceLatencySeconds: 0.008,
        sampleRate: 48_000,
        fftSize: 2048,
        ioBufferFrameSize: 512,
        isMeasured: true
    )

    func teardown() {}
}

private final class ScreenshotLiveBackend: AudioPassthroughBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var configuration = DSPConfiguration()
    private var isTransposeEnabled = false
    private var storedTranspose: PitchTranspose = .zero

    var dspConfiguration: DSPConfiguration {
        lock.lock()
        defer { lock.unlock() }
        return configuration
    }

    var isPitchTransposeEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isTransposeEnabled
    }

    var pitchTranspose: PitchTranspose {
        lock.lock()
        defer { lock.unlock() }
        return storedTranspose
    }

    func updateDSPConfiguration(_ configuration: DSPConfiguration) {
        lock.lock()
        self.configuration = configuration
        lock.unlock()
    }

    func setPitchTransposeEnabled(_ enabled: Bool) {
        lock.lock()
        isTransposeEnabled = enabled
        lock.unlock()
    }

    func setPitchTranspose(_ transpose: PitchTranspose) {
        lock.lock()
        storedTranspose = PitchTranspose(semitones: transpose.semitones)
        lock.unlock()
    }

    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
        ScreenshotLiveSession()
    }
}

private final class ScreenshotFileBackend: AudioFilePlaybackBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var currentState: AudioFilePlaybackState = .idle
    private var storedTime: TimeInterval = 0
    private var storedRate: Float = AudioFilePlaybackSpeed.defaultRate
    private var isStoredTransposeEnabled = false
    private var storedTranspose: PitchTranspose = .zero
    private var storedLoopRange: AudioFileLoopRange?
    private var storedConfig = DSPConfiguration()
    private var eventHandler: (@Sendable (AudioFilePlaybackEvent) -> Void)?

    var state: AudioFilePlaybackState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    var currentTime: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return storedTime
    }

    var playbackRate: Float {
        lock.lock()
        defer { lock.unlock() }
        return storedRate
    }

    var isPitchTransposeEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isStoredTransposeEnabled
    }

    var pitchTranspose: PitchTranspose {
        lock.lock()
        defer { lock.unlock() }
        return storedTranspose
    }

    var loopRange: AudioFileLoopRange? {
        lock.lock()
        defer { lock.unlock() }
        return storedLoopRange
    }

    var dspConfiguration: DSPConfiguration {
        lock.lock()
        defer { lock.unlock() }
        return storedConfig
    }

    var latencyMetrics: FilePlaybackLatencyMetrics? {
        lock.lock()
        let active = currentState.isPlaying
        let config = storedConfig
        let rate = storedRate
        let transposeEnabled = isStoredTransposeEnabled
        lock.unlock()

        guard active else {
            return nil
        }
        let isTimePitchActive = !AudioFilePlaybackSpeed.isDefault(rate) || transposeEnabled
        return FilePlaybackLatencyMetrics(
            dspLatencySeconds: config.latencySeconds(at: 48_000),
            timePitchLatencySeconds: isTimePitchActive ? 0.024 : 0.0,
            outputPresentationLatencySeconds: 0.011,
            sampleRate: 48_000,
            fftSize: config.fftSize,
            isTimePitchActive: isTimePitchActive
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
            duration: 222.0,
            sampleRate: 48_000,
            channelCount: 2,
            frameCount: 10_656_000,
            formatLabel: "WAV"
        )
        lock.lock()
        storedTime = 0
        lock.unlock()
        setState(.stopped(file: metadata))
        return metadata
    }

    func play() throws {
        guard let file = state.loadedFile else {
            throw AudioFilePlaybackError.noFileLoaded
        }
        let device = AudioOutputDevice(
            id: 2,
            uid: "demo-file-output",
            name: "Studio Headphones",
            sampleRate: 48_000
        )
        setState(.playing(file: file, outputDevice: device))
    }

    func pause() {
        if case .playing(let file, _) = state {
            setState(.paused(file: file))
        }
    }

    func stop() {
        lock.lock()
        storedTime = 0
        lock.unlock()
        if let file = state.loadedFile {
            setState(.stopped(file: file))
        }
    }

    func seek(to time: TimeInterval) throws {
        lock.lock()
        storedTime = max(0, time)
        lock.unlock()
    }

    func setPlaybackRate(_ rate: Float) {
        lock.lock()
        storedRate = AudioFilePlaybackSpeed.clamped(rate)
        lock.unlock()
    }

    func setPitchTransposeEnabled(_ enabled: Bool) {
        lock.lock()
        isStoredTransposeEnabled = enabled
        lock.unlock()
    }

    func setPitchTranspose(_ transpose: PitchTranspose) {
        lock.lock()
        storedTranspose = PitchTranspose(semitones: transpose.semitones)
        lock.unlock()
    }

    func setLoopRange(_ range: AudioFileLoopRange?) throws {
        lock.lock()
        storedLoopRange = range
        lock.unlock()
    }

    func updateDSPConfiguration(_ configuration: DSPConfiguration) throws {
        lock.lock()
        storedConfig = configuration
        lock.unlock()
    }

    func releasePlaybackResources() {
        stop()
    }

    func unloadFile() {
        lock.lock()
        storedTime = 0
        storedLoopRange = nil
        lock.unlock()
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
