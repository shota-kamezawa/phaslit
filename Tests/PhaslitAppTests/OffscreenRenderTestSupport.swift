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

// MARK: - Offscreen Theme Isolation

/// Pins the process-local AppKit accent and Aqua variant defaults to standard macOS blue
/// before `NSApplication.shared` caches system colors, avoiding host theme leakage in renders.
@MainActor
enum OffscreenThemeIsolation {
    static let standardAccentColorValue = 4
    static let standardAquaColorVariantValue = 1
    static let standardHighlightColorValue = "0.698039 0.843137 1.000000 Blue"

    private static var isApplied = false

    static func applyStandardMacOSThemeIfNeeded(to userDefaults: UserDefaults = .standard) {
        guard !isApplied else {
            return
        }
        applyStandardMacOSTheme(to: userDefaults)
        isApplied = true
    }

    static func applyStandardMacOSTheme(to userDefaults: UserDefaults = .standard) {
        var domain = userDefaults.volatileDomain(forName: UserDefaults.argumentDomain)
        domain["AppleAccentColor"] = standardAccentColorValue
        domain["AppleAquaColorVariant"] = standardAquaColorVariantValue
        domain["AppleHighlightColor"] = standardHighlightColorValue
        userDefaults.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
    }
}

// MARK: - Shared Offscreen Render Host

enum OffscreenCaptureError: Error {
    case bitmapAllocationFailed
    case pngEncodingFailed
}

@MainActor
final class OffscreenRenderHost {
    private let window: NSWindow
    private let hostingView: NSHostingView<AnyView>
    private let size: CGSize
    private let previousAppAppearance: NSAppearance?

    init<Content: View>(
        rootView: Content,
        appearanceName: NSAppearance.Name,
        size: CGSize,
        windowTitle: String = "Phaslit"
    ) {
        OffscreenThemeIsolation.applyStandardMacOSThemeIfNeeded()
        _ = NSApplication.shared
        self.size = size
        self.previousAppAppearance = NSApp.appearance

        let appearance = NSAppearance(named: appearanceName)
        NSApp.appearance = appearance

        let wrappedView = AnyView(
            ZStack {
                Color(nsColor: .windowBackgroundColor)
                rootView
            }
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, appearanceName == .darkAqua ? .dark : .light)
            .environment(\.controlActiveState, .active)
            .environment(\.locale, PhaslitL10n.currentLocale)
        )

        let hostingView = NSHostingView(rootView: wrappedView)
        hostingView.frame = NSRect(origin: .zero, size: size)
        hostingView.appearance = appearance

        let window = OffscreenActiveAppearanceWindow(
            contentRect: NSRect(x: 80, y: 80, width: size.width, height: size.height),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = windowTitle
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

    func capturePNG(scale: Int = 2) throws -> Data {
        hostingView.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        let pixelWidth = Int(size.width) * scale
        let pixelHeight = Int(size.height) * scale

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
            throw OffscreenCaptureError.bitmapAllocationFailed
        }
        bitmapRep.size = size

        hostingView.cacheDisplay(in: hostingView.bounds, to: bitmapRep)

        guard let pngData = bitmapRep.representation(using: .png, properties: [:]) else {
            throw OffscreenCaptureError.pngEncodingFailed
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

private final class OffscreenActiveAppearanceWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var isKeyWindow: Bool { true }
}

// MARK: - Synthetic Spectrum & PNG Verification Helpers

enum OffscreenTestFixtures {
    static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    static let sampleProcesses: [AudioProcess] = [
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

    static func builtInSpeakers(for language: PhaslitLanguage) -> AudioOutputDevice {
        AudioOutputDevice(
            id: 10,
            uid: "demo-builtin-speakers",
            name: language == .ja ? "MacBook Pro スピーカー" : "MacBook Pro Speakers",
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .builtIn,
            isDefault: true
        )
    }

    static var builtInSpeakers: AudioOutputDevice {
        builtInSpeakers(for: PhaslitL10n.currentLanguage)
    }

    static let studioHeadphones = AudioOutputDevice(
        id: 11,
        uid: "demo-studio-headphones",
        name: "Studio Headphones",
        outputChannelCount: 2,
        sampleRate: 48_000,
        transportType: .usb,
        isDefault: false
    )

    static func builtInMic(for language: PhaslitLanguage) -> AudioInputDevice {
        AudioInputDevice(
            id: 100,
            uid: "demo-builtin-mic",
            name: language == .ja ? "MacBook Pro マイク" : "MacBook Pro Microphone",
            inputChannelCount: 1,
            sampleRate: 48_000,
            transportType: .builtIn,
            isDefault: true
        )
    }

    static var builtInMic: AudioInputDevice {
        builtInMic(for: PhaslitL10n.currentLanguage)
    }

    static let usbInterfaceInput = AudioInputDevice(
        id: 101,
        uid: "demo-usb-interface",
        name: "USB Audio Interface",
        inputChannelCount: 2,
        sampleRate: 48_000,
        transportType: .usb,
        isDefault: false
    )

    /// Writes a deterministic, musically structured 2D stereo spectrum frame:
    /// center kick/bass + lead vocal, left/right guitars, and wide high-frequency ambience.
    static func publishSyntheticStereoSpectrum(to buffer: SpatialSpectrumBuffer) {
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

                    let bassEnergy =
                        0.88
                        * gaussian(x: pan, mean: 0.0, sigma: 0.16)
                        * gaussian(x: logFreq, mean: log10(82.0), sigma: 0.24)

                    let vocalMain =
                        0.96
                        * gaussian(x: pan, mean: 0.0, sigma: 0.13)
                        * gaussian(x: logFreq, mean: log10(920.0), sigma: 0.34)
                    let vocalPresence =
                        0.74
                        * gaussian(x: pan, mean: 0.0, sigma: 0.15)
                        * gaussian(x: logFreq, mean: log10(2_400.0), sigma: 0.22)

                    let leftGuitar =
                        0.90
                        * gaussian(x: pan, mean: -0.78, sigma: 0.18)
                        * gaussian(x: logFreq, mean: log10(780.0), sigma: 0.36)

                    let rightGuitar =
                        0.85
                        * gaussian(x: pan, mean: 0.76, sigma: 0.19)
                        * gaussian(x: logFreq, mean: log10(1_050.0), sigma: 0.35)

                    let highShimmer =
                        0.46
                        * (gaussian(x: pan, mean: -0.58, sigma: 0.34)
                            + gaussian(x: pan, mean: 0.58, sigma: 0.34))
                        * gaussian(x: logFreq, mean: log10(8_500.0), sigma: 0.28)

                    let stereoBed =
                        0.22
                        * gaussian(x: pan, mean: 0.0, sigma: 0.72)
                        * gaussian(x: logFreq, mean: log10(420.0), sigma: 0.45)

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

    /// Writes a deterministic, musically structured 2D Motion-axis spectrum frame:
    /// steady backing harmony on the negative `u_motion` side and moving lead/riff phrases
    /// on the positive `u_motion` side.
    static func publishSyntheticMotionSpectrum(to buffer: SpatialSpectrumBuffer) {
        let config = buffer.configuration
        let cols = config.panColumns
        let bands = config.frequencyBands

        buffer.writeRealtime { cells in
            var peak: Float = 0.0

            for band in 0..<bands {
                let freqHz = config.bandFrequencyBounds(for: band).centerHz
                let logFreq = log10(Double(max(freqHz, 20.0)))

                for col in 0..<cols {
                    let motion = Double(config.pan(forColumn: col))

                    let steadyLowBacking =
                        0.84
                        * gaussian(x: motion, mean: -0.52, sigma: 0.22)
                        * gaussian(x: logFreq, mean: log10(130.0), sigma: 0.28)

                    let steadyPadBacking =
                        0.72
                        * gaussian(x: motion, mean: -0.34, sigma: 0.26)
                        * gaussian(x: logFreq, mean: log10(520.0), sigma: 0.36)

                    let leadPhrase =
                        0.96
                        * gaussian(x: motion, mean: 0.68, sigma: 0.16)
                        * gaussian(x: logFreq, mean: log10(1_250.0), sigma: 0.30)

                    let leadHarmonics =
                        0.76
                        * gaussian(x: motion, mean: 0.64, sigma: 0.19)
                        * gaussian(x: logFreq, mean: log10(3_400.0), sigma: 0.24)

                    let transientAir =
                        0.48
                        * gaussian(x: motion, mean: 0.50, sigma: 0.26)
                        * gaussian(x: logFreq, mean: log10(9_000.0), sigma: 0.25)

                    let neutralBed =
                        0.18
                        * gaussian(x: motion, mean: 0.0, sigma: 0.62)
                        * gaussian(x: logFreq, mean: log10(480.0), sigma: 0.45)

                    let combined = min(
                        max(
                            Float(
                                max(
                                    steadyLowBacking,
                                    steadyPadBacking,
                                    leadPhrase,
                                    leadHarmonics,
                                    transientAir
                                ) + neutralBed * 0.35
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

    static func assertValidPNG(
        _ data: Data,
        expectedSize: CGSize,
        scale: Int = 2,
        minimumDistinctColors: Int = 12,
        sceneName: String
    ) {
        #expect(data.count > 1_024, "Expected non-trivial PNG payload for \(sceneName)")

        let header = [UInt8](data.prefix(pngSignature.count))
        #expect(header == pngSignature, "Invalid PNG signature for \(sceneName)")

        guard let rep = NSBitmapImageRep(data: data) else {
            Issue.record("Failed to decode NSBitmapImageRep from PNG for \(sceneName)")
            return
        }

        let expectedPixelWidth = Int(expectedSize.width) * scale
        let expectedPixelHeight = Int(expectedSize.height) * scale
        #expect(
            rep.pixelsWide == expectedPixelWidth,
            "Unexpected pixel width for \(sceneName): \(rep.pixelsWide)"
        )
        #expect(
            rep.pixelsHigh == expectedPixelHeight,
            "Unexpected pixel height for \(sceneName): \(rep.pixelsHigh)"
        )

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
            sampledColors.count >= minimumDistinctColors,
            "Expected varied UI colors in rendered image \(sceneName), found \(sampledColors.count)"
        )
    }

    private static func gaussian(x: Double, mean: Double, sigma: Double) -> Double {
        let delta = (x - mean) / max(1e-6, sigma)
        return exp(-0.5 * delta * delta)
    }
}

// MARK: - Deterministic Mock Backends & Catalogs

struct OffscreenMockPermissionChecker: AudioCapturePermissionChecking {
    let status: AudioCapturePermissionStatus
    let systemSettingsURL: URL? = nil

    init(status: AudioCapturePermissionStatus = .granted) {
        self.status = status
    }

    func checkStatus() -> AudioCapturePermissionStatus {
        status
    }
}

struct OffscreenMockOutputDeviceCatalog: AudioOutputDeviceCataloging {
    let devices: [AudioOutputDevice]
    let defaultDevice: AudioOutputDevice?

    func fetchOutputDevices() throws -> [AudioOutputDevice] { devices }
    func fetchDefaultOutputDevice() throws -> AudioOutputDevice? { defaultDevice }
}

struct OffscreenMockMicPermissionChecker: MicrophonePermissionChecking {
    let status: MicrophonePermissionStatus
    let systemSettingsURL: URL? = nil

    init(status: MicrophonePermissionStatus = .authorized) {
        self.status = status
    }

    func checkStatus() -> MicrophonePermissionStatus { status }
    func requestAccess() async -> MicrophonePermissionStatus { status }
}

struct OffscreenMockInputDeviceCatalog: AudioInputDeviceCataloging {
    let devices: [AudioInputDevice]
    let defaultDevice: AudioInputDevice?

    func fetchInputDevices() throws -> [AudioInputDevice] { devices }
    func fetchDefaultInputDevice() throws -> AudioInputDevice? { defaultDevice }
}

final class OffscreenMockMonitorSession: InputMonitorSession, @unchecked Sendable {
    let inputDevice: AudioInputDevice
    let outputDevice: AudioOutputDevice
    let requestedBufferSize: InputMonitorBufferSize
    let actualBufferFrameSize: UInt32
    let isAggregateDevice = false
    let levelSnapshot: InputMonitorLevelSnapshot
    let latencyMetrics: InputMonitorLatencyMetrics?

    init(
        inputDevice: AudioInputDevice,
        outputDevice: AudioOutputDevice,
        bufferSize: InputMonitorBufferSize,
        levelSnapshot: InputMonitorLevelSnapshot = InputMonitorLevelSnapshot(
            leftPeak: 0.78,
            rightPeak: 0.74,
            leftRMS: 0.42,
            rightRMS: 0.39,
            isClipping: false,
            frameCount: 128
        )
    ) {
        self.inputDevice = inputDevice
        self.outputDevice = outputDevice
        self.requestedBufferSize = bufferSize
        self.actualBufferFrameSize = bufferSize.rawValue
        self.levelSnapshot = levelSnapshot
        self.latencyMetrics = InputMonitorLatencyMetrics(
            inputDeviceLatencySeconds: 0.002,
            audioIOBufferLatencySeconds: Double(bufferSize.rawValue) / 48_000.0,
            outputDeviceLatencySeconds: 0.003,
            sampleRate: 48_000,
            ioBufferFrameSize: Int(bufferSize.rawValue),
            isAggregateDevice: false,
            isMeasured: true
        )
    }

    func teardown() {}
}

final class OffscreenMockMonitorBackend: InputMonitorBackend, @unchecked Sendable {
    let outputDevice: AudioOutputDevice
    let levelSnapshot: InputMonitorLevelSnapshot
    private let startError: (any Error)?

    init(
        outputDevice: AudioOutputDevice = OffscreenTestFixtures.builtInSpeakers,
        levelSnapshot: InputMonitorLevelSnapshot = InputMonitorLevelSnapshot(
            leftPeak: 0.78,
            rightPeak: 0.74,
            leftRMS: 0.42,
            rightRMS: 0.39,
            isClipping: false,
            frameCount: 128
        ),
        startError: (any Error)? = nil
    ) {
        self.outputDevice = outputDevice
        self.levelSnapshot = levelSnapshot
        self.startError = startError
    }

    func startSession(
        inputDevice: AudioInputDevice,
        bufferSize: InputMonitorBufferSize,
        controlStore: InputMonitorControlStore
    ) throws -> any InputMonitorSession {
        if let startError {
            throw startError
        }
        return OffscreenMockMonitorSession(
            inputDevice: inputDevice,
            outputDevice: outputDevice,
            bufferSize: bufferSize,
            levelSnapshot: levelSnapshot
        )
    }
}

final class OffscreenMockLiveSession: AudioPassthroughSession, @unchecked Sendable {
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

final class OffscreenMockLiveBackend: AudioPassthroughBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var configuration = DSPConfiguration()
    private var isTransposeEnabled = false
    private var storedTranspose: PitchTranspose = .zero
    private let startError: (any Error)?

    init(startError: (any Error)? = nil) {
        self.startError = startError
    }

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
        if let startError {
            throw startError
        }
        return OffscreenMockLiveSession()
    }
}

final class OffscreenMockFileBackend: AudioFilePlaybackBackend, @unchecked Sendable {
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
