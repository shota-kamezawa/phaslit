import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitFilePlayback
import PhaslitLiveCapture
import Testing

@testable import PhaslitApplication

@Suite("AudioInputCoordinator Tests")
struct AudioInputCoordinatorTests {
    @Test("Switching modes tears down the previously active engine and is idempotent")
    func switchModeTearsDownPrevious() throws {
        let liveBackend = MockCoordinatorLiveBackend()
        let fileBackend = MockFilePlaybackBackend()
        let coordinator = AudioInputCoordinator(
            liveEngine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend)
        )

        #expect(coordinator.mode == .liveCapture)

        // Switching to the already-active mode is a no-op.
        coordinator.switchMode(to: .liveCapture)
        #expect(coordinator.mode == .liveCapture)
        #expect(fileBackend.releaseCount == 0)

        // Start live capture, then switch to file playback -> live tap torn down.
        _ = try coordinator.startLiveCapture(source: .systemAudio)
        #expect(liveBackend.createdSessions.count == 1)
        #expect(liveBackend.createdSessions[0].teardownCount == 0)

        coordinator.switchMode(to: .filePlayback)
        #expect(coordinator.mode == .filePlayback)
        #expect(coordinator.liveEngine.state == .stopped)
        #expect(liveBackend.createdSessions[0].teardownCount == 1)

        // Load & play file, then switch back to live capture -> file resources released, metadata preserved.
        let metadata = try coordinator.loadAudioFile(at: URL(fileURLWithPath: "/tmp/track.wav"))
        try coordinator.playFile()
        #expect(coordinator.fileEngine.state.isPlaying)

        let releaseCountBeforeSwitch = fileBackend.releaseCount
        coordinator.switchMode(to: .liveCapture)
        #expect(coordinator.mode == .liveCapture)
        #expect(fileBackend.releaseCount == releaseCountBeforeSwitch + 1)
        #expect(coordinator.fileEngine.state == .stopped(file: metadata))
        #expect(coordinator.fileEngine.loadedFile == metadata)
    }

    @Test("loadAudioFile and playFile tear down active live capture")
    func fileOperationsTearDownLiveCapture() throws {
        let liveBackend = MockCoordinatorLiveBackend()
        let fileBackend = MockFilePlaybackBackend()
        let coordinator = AudioInputCoordinator(
            liveEngine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend)
        )

        _ = try coordinator.startLiveCapture(source: .systemAudio)
        #expect(liveBackend.createdSessions.count == 1)
        #expect(liveBackend.createdSessions[0].teardownCount == 0)

        // Loading a file switches mode and stops live capture.
        let metadata = try coordinator.loadAudioFile(at: URL(fileURLWithPath: "/tmp/song.wav"))
        #expect(coordinator.mode == .filePlayback)
        #expect(coordinator.liveEngine.state == .stopped)
        #expect(liveBackend.createdSessions[0].teardownCount == 1)
        #expect(coordinator.fileEngine.loadedFile == metadata)

        // Start live capture again, then call playFile() directly -> live tap torn down first.
        _ = try coordinator.startLiveCapture(source: .systemAudio)
        #expect(coordinator.mode == .liveCapture)
        #expect(liveBackend.createdSessions.count == 2)
        #expect(liveBackend.createdSessions[1].teardownCount == 0)

        try coordinator.playFile()
        #expect(coordinator.mode == .filePlayback)
        #expect(coordinator.liveEngine.state == .stopped)
        #expect(liveBackend.createdSessions[1].teardownCount == 1)
        #expect(coordinator.fileEngine.state.isPlaying)
    }

    @Test("Failed loadAudioFile leaves active live capture untouched")
    func failedLoadPreservesLiveCapture() throws {
        let liveBackend = MockCoordinatorLiveBackend()
        let fileBackend = MockFilePlaybackBackend()
        let coordinator = AudioInputCoordinator(
            liveEngine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend)
        )

        _ = try coordinator.startLiveCapture(source: .systemAudio)
        fileBackend.nextLoadError = .fileNotFound(fileName: "missing.wav")

        #expect(throws: AudioFilePlaybackError.fileNotFound(fileName: "missing.wav")) {
            _ = try coordinator.loadAudioFile(at: URL(fileURLWithPath: "/tmp/missing.wav"))
        }
        #expect(coordinator.mode == .liveCapture)
        #expect(coordinator.liveEngine.state.isRunning)
        #expect(liveBackend.createdSessions[0].teardownCount == 0)
    }

    @Test("startLiveCapture releases file playback resources while keeping file metadata")
    func startLiveCaptureReleasesFilePlayback() throws {
        let liveBackend = MockCoordinatorLiveBackend()
        let fileBackend = MockFilePlaybackBackend()
        let coordinator = AudioInputCoordinator(
            liveEngine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend)
        )

        let metadata = try coordinator.loadAudioFile(at: URL(fileURLWithPath: "/tmp/song.wav"))
        try coordinator.playFile()
        #expect(coordinator.fileEngine.state.isPlaying)

        _ = try coordinator.startLiveCapture(source: .systemAudio)
        #expect(coordinator.mode == .liveCapture)
        #expect(coordinator.liveEngine.state.isRunning)
        #expect(fileBackend.releaseCount == 1)
        #expect(!coordinator.fileEngine.state.isPlaying)
        #expect(coordinator.fileEngine.loadedFile == metadata)
    }

    @Test("pauseFile, stopFile, seekFile, unloadFile, and stopAll forward correctly")
    func transportAndStopAll() throws {
        let liveBackend = MockCoordinatorLiveBackend()
        let fileBackend = MockFilePlaybackBackend()
        let coordinator = AudioInputCoordinator(
            liveEngine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend)
        )

        let metadata = try coordinator.loadAudioFile(at: URL(fileURLWithPath: "/tmp/song.wav"))
        try coordinator.playFile()
        coordinator.pauseFile()
        #expect(coordinator.fileEngine.state == .paused(file: metadata))

        try coordinator.seekFile(to: 4.5)
        #expect(fileBackend.seekTargets == [4.5])
        #expect(coordinator.fileEngine.currentTime == 4.5)

        coordinator.setFilePlaybackRate(0.75)
        #expect(coordinator.fileEngine.playbackRate == 0.75)
        #expect(fileBackend.recordedRates == [0.75])

        coordinator.setFilePitchTranspose(PitchTranspose(semitones: -4))
        coordinator.setFilePitchTransposeEnabled(true)
        #expect(coordinator.fileEngine.pitchTranspose == PitchTranspose(semitones: -4))
        #expect(coordinator.fileEngine.isPitchTransposeEnabled)
        #expect(fileBackend.recordedTransposes == [PitchTranspose(semitones: -4)])
        #expect(fileBackend.recordedTransposeEnabled == [true])
        #expect(coordinator.liveEngine.pitchTranspose == .zero)
        #expect(!coordinator.liveEngine.isPitchTransposeEnabled)

        coordinator.setLivePitchTranspose(PitchTranspose(semitones: 3))
        coordinator.setLivePitchTransposeEnabled(true)
        #expect(coordinator.liveEngine.pitchTranspose == PitchTranspose(semitones: 3))
        #expect(coordinator.liveEngine.isPitchTransposeEnabled)
        #expect(liveBackend.recordedTransposes == [PitchTranspose(semitones: 3)])
        #expect(liveBackend.recordedTransposeEnabled == [true])
        #expect(coordinator.fileEngine.pitchTranspose == PitchTranspose(semitones: -4))
        #expect(coordinator.fileEngine.isPitchTransposeEnabled)

        let loopRange = try AudioFileLoopRange(start: 1.0, end: 5.0, fileDuration: metadata.duration)
        try coordinator.setFileLoopRange(loopRange)
        #expect(coordinator.fileEngine.loopRange == loopRange)
        try coordinator.setFileLoopRange(nil)
        #expect(coordinator.fileEngine.loopRange == nil)

        coordinator.stopFile()
        #expect(coordinator.fileEngine.state == .stopped(file: metadata))
        #expect(coordinator.fileEngine.currentTime == 0)

        try coordinator.playFile()
        coordinator.stopAll()
        #expect(coordinator.liveEngine.state == .stopped)
        #expect(coordinator.fileEngine.state == .stopped(file: metadata))
        #expect(coordinator.fileEngine.loadedFile == metadata)

        coordinator.unloadFile()
        #expect(coordinator.fileEngine.state == .idle)
    }

    @Test("shutdown and deinit clear event handlers and release all resources")
    func shutdownAndDeinitCleanup() throws {
        let liveBackend = MockCoordinatorLiveBackend()
        let fileBackend = MockFilePlaybackBackend()

        do {
            let coordinator = AudioInputCoordinator(
                liveEngine: ProcessTapAudioEngine(backend: liveBackend),
                fileEngine: AudioFilePlaybackEngine(backend: fileBackend)
            )
            coordinator.fileEngine.setEventHandler { _ in }
            #expect(fileBackend.hasEventHandler)

            _ = try coordinator.loadAudioFile(at: URL(fileURLWithPath: "/tmp/a.wav"))
            try coordinator.playFile()
            coordinator.shutdown()

            #expect(!fileBackend.hasEventHandler)
            #expect(coordinator.liveEngine.state == .stopped)
            #expect(coordinator.fileEngine.state == .idle)
            #expect(fileBackend.unloadCount == 1)

            // Start live capture again and let deinit clean it up automatically.
            _ = try coordinator.startLiveCapture(source: .systemAudio)
            #expect(liveBackend.createdSessions.count == 1)
            #expect(liveBackend.createdSessions[0].teardownCount == 0)
        }

        #expect(liveBackend.createdSessions[0].teardownCount == 1)
        #expect(fileBackend.unloadCount >= 2)
    }

    @Test("updateDSPConfiguration propagates to both engines and currentLatencyMetrics tracks active mode")
    func updateDSPConfigurationAndCurrentLatencyMetrics() throws {
        let liveBackend = MockCoordinatorLiveBackend()
        let fileBackend = MockFilePlaybackBackend()
        let coordinator = AudioInputCoordinator(
            liveEngine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend)
        )

        #expect(coordinator.dspConfiguration == .standard)
        #expect(coordinator.currentLatencyMetrics == nil)

        _ = try coordinator.startLiveCapture(source: .systemAudio)
        if case .liveCapture(let liveMetrics) = coordinator.currentLatencyMetrics {
            #expect(liveMetrics.fftSize == 2048)
        } else {
            Issue.record("Expected liveCapture latency metrics while live capture is running")
        }

        try coordinator.updateDSPConfiguration(.lowLatency)
        #expect(coordinator.liveEngine.dspConfiguration == .lowLatency)
        #expect(coordinator.fileEngine.dspConfiguration == .lowLatency)
        #expect(liveBackend.createdSessions.count == 2)
        if case .liveCapture(let liveMetrics) = coordinator.currentLatencyMetrics {
            #expect(liveMetrics.fftSize == 1024)
        } else {
            Issue.record("Expected updated liveCapture latency metrics after FFT switch")
        }

        _ = try coordinator.loadAudioFile(at: URL(fileURLWithPath: "/tmp/track.wav"))
        try coordinator.playFile()
        if case .filePlayback(let fileMetrics) = coordinator.currentLatencyMetrics {
            #expect(fileMetrics.fftSize == 1024)
        } else {
            Issue.record("Expected filePlayback latency metrics while file playback is running")
        }
    }

    @Test("setOutputDeviceSelection synchronizes live and file engines and preserves mode-switch exclusivity")
    func outputDeviceSelectionSyncAndModeSwitchExclusivity() throws {
        let liveBackend = MockCoordinatorLiveBackend()
        let fileBackend = MockFilePlaybackBackend()
        let coordinator = AudioInputCoordinator(
            liveEngine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend)
        )

        let dacSelection = AudioOutputDeviceSelection.device(uid: "usb-dac-uid")
        coordinator.setOutputDeviceSelection(dacSelection)
        #expect(coordinator.outputDeviceSelection == dacSelection)
        #expect(coordinator.liveEngine.outputDeviceSelection == dacSelection)
        #expect(coordinator.fileEngine.outputDeviceSelection == dacSelection)
        #expect(fileBackend.recordedOutputDeviceSelections.last == dacSelection)

        _ = try coordinator.startLiveCapture(source: .systemAudio)
        #expect(liveBackend.recordedOutputDeviceSelections == [dacSelection])
        #expect(liveBackend.createdSessions.count == 1)
        #expect(liveBackend.createdSessions[0].teardownCount == 0)

        // Switching to file playback tears down live capture while retaining the shared output selection.
        _ = try coordinator.loadAudioFile(at: URL(fileURLWithPath: "/tmp/track.wav"))
        try coordinator.playFile()
        #expect(coordinator.mode == .filePlayback)
        #expect(liveBackend.createdSessions[0].teardownCount == 1)
        #expect(coordinator.liveEngine.outputDeviceSelection == dacSelection)
        #expect(coordinator.fileEngine.outputDeviceSelection == dacSelection)

        // Switching back to live capture releases file playback and starts live capture with the same selection.
        let releaseCountBeforeLiveRestart = fileBackend.releaseCount
        _ = try coordinator.startLiveCapture(source: .systemAudio)
        #expect(coordinator.mode == .liveCapture)
        #expect(fileBackend.releaseCount == releaseCountBeforeLiveRestart + 1)
        #expect(liveBackend.recordedOutputDeviceSelections == [dacSelection, dacSelection])
    }

    @Test("startLiveCapture and playFile release the previous engine before starting the next")
    func startLiveCaptureAndPlayFileReleasePreviousEngineBeforeStartingNext() throws {
        let events = LifecycleEventRecorder()
        let liveBackend = MockCoordinatorLiveBackend()
        liveBackend.onLifecycleEvent = { events.append($0) }
        let fileBackend = MockFilePlaybackBackend()
        fileBackend.onLifecycleEvent = { events.append($0) }
        let coordinator = AudioInputCoordinator(
            liveEngine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend)
        )

        _ = try coordinator.loadAudioFile(at: URL(fileURLWithPath: "/tmp/track.wav"))
        try coordinator.playFile()
        events.reset()

        _ = try coordinator.startLiveCapture(source: .systemAudio)
        #expect(events.snapshot() == ["file.release", "live.start"])

        events.reset()
        try coordinator.playFile()
        #expect(events.snapshot() == ["live.teardown", "file.play"])
    }

    @Test("updateDSPConfiguration rolls back the inactive engine when the active engine fails")
    func updateDSPConfigurationRollsBackInactiveEngineOnFailure() throws {
        let liveBackend = MockCoordinatorLiveBackend()
        let fileBackend = MockFilePlaybackBackend()
        let coordinator = AudioInputCoordinator(
            liveEngine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend)
        )

        // In liveCapture mode, failing liveEngine restart rolls back fileEngine's configuration.
        _ = try coordinator.startLiveCapture(source: .systemAudio)
        liveBackend.nextStartError = .unsupportedAudioFormat(description: "simulated live restart failure")
        #expect(throws: AudioCaptureError.unsupportedAudioFormat(description: "simulated live restart failure")) {
            try coordinator.updateDSPConfiguration(.lowLatency)
        }
        #expect(coordinator.liveEngine.dspConfiguration == .standard)
        #expect(coordinator.fileEngine.dspConfiguration == .standard)

        // In filePlayback mode, failing fileEngine update rolls back liveEngine's configuration.
        _ = try coordinator.loadAudioFile(at: URL(fileURLWithPath: "/tmp/track.wav"))
        try coordinator.playFile()
        fileBackend.nextUpdateDSPConfigurationError = .engineSetupFailed(description: "simulated file update failure")
        #expect(throws: AudioFilePlaybackError.engineSetupFailed(description: "simulated file update failure")) {
            try coordinator.updateDSPConfiguration(.lowLatency)
        }
        #expect(coordinator.liveEngine.dspConfiguration == .standard)
        #expect(coordinator.fileEngine.dspConfiguration == .standard)
    }
}

// MARK: - Test Doubles

private final class LifecycleEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []

    func append(_ event: String) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    func reset() {
        lock.lock()
        events.removeAll()
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

private final class MockCoordinatorLiveSession: AudioPassthroughSession, @unchecked Sendable {
    let outputDevice: AudioOutputDevice
    let latencyMetrics: LiveCaptureLatencyMetrics?
    private let onTeardown: (@Sendable () -> Void)?
    private let lock = NSLock()
    private var _teardownCount = 0

    var teardownCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _teardownCount
    }

    init(
        outputDevice: AudioOutputDevice,
        dspConfiguration: DSPConfiguration = .standard,
        onTeardown: (@Sendable () -> Void)? = nil
    ) {
        self.outputDevice = outputDevice
        self.onTeardown = onTeardown
        let rate = outputDevice.sampleRate > 0 ? outputDevice.sampleRate : 48_000.0
        self.latencyMetrics = LiveCaptureLatencyMetrics(
            dspLatencySeconds: dspConfiguration.latencySeconds(at: rate),
            audioIOBufferLatencySeconds: 1096.0 / rate,
            outputDeviceLatencySeconds: 494.0 / rate,
            sampleRate: rate,
            fftSize: dspConfiguration.fftSize,
            ioBufferFrameSize: 512,
            isMeasured: true
        )
    }

    func teardown() {
        lock.lock()
        _teardownCount += 1
        lock.unlock()
        onTeardown?()
    }
}

private final class MockCoordinatorLiveBackend: AudioPassthroughBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _dspConfiguration: DSPConfiguration = .standard
    private var _isPitchTransposeEnabled = false
    private var _pitchTranspose: PitchTranspose = .zero
    private var _recordedTransposeEnabled: [Bool] = []
    private var _recordedTransposes: [PitchTranspose] = []
    private var _recordedOutputDeviceSelections: [AudioOutputDeviceSelection] = []
    private var _createdSessions: [MockCoordinatorLiveSession] = []
    var nextStartError: AudioCaptureError?
    var onLifecycleEvent: (@Sendable (String) -> Void)?

    var dspConfiguration: DSPConfiguration {
        lock.lock()
        defer { lock.unlock() }
        return _dspConfiguration
    }

    var isPitchTransposeEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isPitchTransposeEnabled
    }

    var pitchTranspose: PitchTranspose {
        lock.lock()
        defer { lock.unlock() }
        return _pitchTranspose
    }

    var recordedTransposeEnabled: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return _recordedTransposeEnabled
    }

    var recordedTransposes: [PitchTranspose] {
        lock.lock()
        defer { lock.unlock() }
        return _recordedTransposes
    }

    func updateDSPConfiguration(_ configuration: DSPConfiguration) {
        lock.lock()
        _dspConfiguration = configuration
        lock.unlock()
    }

    func setPitchTransposeEnabled(_ enabled: Bool) {
        lock.lock()
        _isPitchTransposeEnabled = enabled
        _recordedTransposeEnabled.append(enabled)
        lock.unlock()
    }

    func setPitchTranspose(_ transpose: PitchTranspose) {
        let sanitized = PitchTranspose(semitones: transpose.semitones)
        lock.lock()
        _pitchTranspose = sanitized
        _recordedTransposes.append(sanitized)
        lock.unlock()
    }

    var recordedOutputDeviceSelections: [AudioOutputDeviceSelection] {
        lock.lock()
        defer { lock.unlock() }
        return _recordedOutputDeviceSelections
    }

    var createdSessions: [MockCoordinatorLiveSession] {
        lock.lock()
        defer { lock.unlock() }
        return _createdSessions
    }

    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
        try startSession(for: source, outputDeviceSelection: .systemDefault)
    }

    func startSession(
        for source: AudioCaptureSource,
        outputDeviceSelection: AudioOutputDeviceSelection
    ) throws -> any AudioPassthroughSession {
        lock.lock()
        if let error = nextStartError {
            nextStartError = nil
            lock.unlock()
            throw error
        }
        let config = _dspConfiguration
        let lifecycle = onLifecycleEvent
        _recordedOutputDeviceSelections.append(outputDeviceSelection)
        let session = MockCoordinatorLiveSession(
            outputDevice: AudioOutputDevice(id: 50, uid: "TestOut", name: "TestOut", sampleRate: 48_000),
            dspConfiguration: config,
            onTeardown: { lifecycle?("live.teardown") }
        )
        _createdSessions.append(session)
        lock.unlock()
        lifecycle?("live.start")
        return session
    }
}
