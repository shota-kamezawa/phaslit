import CoreAudio
import Foundation
import Testing

@testable import PhaslitAudio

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
}

// MARK: - Test Doubles

private final class MockCoordinatorLiveSession: AudioPassthroughSession, @unchecked Sendable {
    let outputDevice: AudioOutputDevice
    private let lock = NSLock()
    private var _teardownCount = 0

    var teardownCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _teardownCount
    }

    init(outputDevice: AudioOutputDevice) {
        self.outputDevice = outputDevice
    }

    func teardown() {
        lock.lock()
        _teardownCount += 1
        lock.unlock()
    }
}

private final class MockCoordinatorLiveBackend: AudioPassthroughBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _createdSessions: [MockCoordinatorLiveSession] = []

    var createdSessions: [MockCoordinatorLiveSession] {
        lock.lock()
        defer { lock.unlock() }
        return _createdSessions
    }

    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
        let session = MockCoordinatorLiveSession(
            outputDevice: AudioOutputDevice(id: 50, uid: "TestOut", name: "TestOut", sampleRate: 48_000)
        )
        lock.lock()
        _createdSessions.append(session)
        lock.unlock()
        return session
    }
}
