import CoreAudio
import Foundation
import Testing
@testable import PhaslitAudio

@Suite("ProcessTapAudioEngine Tests")
struct ProcessTapAudioEngineTests {
    @Test("Starts, tracks running state, and tears down cleanly on stop")
    func startAndStopLifecycle() throws {
        let outputDevice = AudioOutputDevice(id: 42, uid: "BuiltInSpeaker", name: "Speakers")
        let backend = MockPassthroughBackend(outputDevice: outputDevice)
        let engine = ProcessTapAudioEngine(backend: backend)

        #expect(engine.state == .stopped)

        let returnedDevice = try engine.start(source: .systemAudio)
        #expect(returnedDevice == outputDevice)
        #expect(engine.state == .running(source: .systemAudio, outputDevice: outputDevice))
        #expect(backend.createdSessions.count == 1)
        #expect(backend.createdSessions[0].teardownCount == 0)

        engine.stop()
        #expect(engine.state == .stopped)
        #expect(backend.createdSessions[0].teardownCount == 1)

        // Subsequent stop is a safe no-op.
        engine.stop()
        #expect(backend.createdSessions[0].teardownCount == 1)
    }

    @Test("Switching sources tears down previous session before creating the new one")
    func switchingSourceTearsDownPreviousSession() throws {
        let outputDevice = AudioOutputDevice(id: 42, uid: "BuiltInSpeaker", name: "Speakers")
        let backend = MockPassthroughBackend(outputDevice: outputDevice)
        let engine = ProcessTapAudioEngine(backend: backend)

        let process = AudioProcess(
            id: 101,
            pid: 5_000,
            bundleID: "com.apple.Music",
            name: "Music",
            isRunning: true,
            isRunningOutput: true
        )

        try engine.start(source: .systemAudio)
        try engine.start(source: .process(process))

        #expect(backend.createdSessions.count == 2)
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(backend.createdSessions[1].teardownCount == 0)
        #expect(engine.state == .running(source: .process(process), outputDevice: outputDevice))
    }

    @Test("Failed source switch still tears down prior session and resets state to stopped")
    func failedStartResetsStateAndTearsDownOldSession() throws {
        let outputDevice = AudioOutputDevice(id: 42, uid: "BuiltInSpeaker", name: "Speakers")
        let backend = MockPassthroughBackend(outputDevice: outputDevice)
        let engine = ProcessTapAudioEngine(backend: backend)

        try engine.start(source: .systemAudio)
        backend.nextError = AudioCaptureError.tapCreationFailed(status: -1)

        #expect(throws: AudioCaptureError.tapCreationFailed(status: -1)) {
            try engine.start(source: .systemAudio)
        }
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(engine.state == .stopped)
    }

    @Test("Deallocating engine tears down active session automatically")
    func deinitTearsDownActiveSession() throws {
        let outputDevice = AudioOutputDevice(id: 42, uid: "BuiltInSpeaker", name: "Speakers")
        let backend = MockPassthroughBackend(outputDevice: outputDevice)

        do {
            let engine = ProcessTapAudioEngine(backend: backend)
            try engine.start(source: .systemAudio)
            #expect(backend.createdSessions.count == 1)
            #expect(backend.createdSessions[0].teardownCount == 0)
        }

        #expect(backend.createdSessions[0].teardownCount == 1)
    }

    @Test("AudioCaptureError formats OSStatus codes and provides non-empty descriptions")
    func errorDescriptionsAndStatusFormatting() {
        let fourCCStatus = OSStatus(kAudioHardwareUnknownPropertyError)
        let formattedFourCC = AudioCaptureError.formatStatus(fourCCStatus)
        #expect(formattedFourCC.contains("who?"))

        let numericStatus: OSStatus = -1
        #expect(AudioCaptureError.formatStatus(numericStatus) == "OSStatus -1")

        let errors: [AudioCaptureError] = [
            .noDefaultOutputDevice,
            .devicePropertyUnavailable(property: "test", status: -1),
            .selfProcessNotFound,
            .processNotFound(99),
            .tapCreationFailed(status: -1),
            .aggregateDeviceCreationFailed(status: -1),
            .unsupportedAudioFormat(description: "int16"),
            .ioProcCreationFailed(status: -1),
            .ioStartFailed(status: -1),
        ]
        for error in errors {
            #expect(error.errorDescription?.isEmpty == false)
        }
    }
}

// MARK: - Mocks

private final class MockPassthroughSession: AudioPassthroughSession, @unchecked Sendable {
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
        defer { lock.unlock() }
        _teardownCount += 1
    }
}

private final class MockPassthroughBackend: AudioPassthroughBackend, @unchecked Sendable {
    let outputDevice: AudioOutputDevice
    private let lock = NSLock()
    private var _createdSessions: [MockPassthroughSession] = []
    private var _nextError: (any Error)?

    var createdSessions: [MockPassthroughSession] {
        lock.lock()
        defer { lock.unlock() }
        return _createdSessions
    }

    var nextError: (any Error)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _nextError
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _nextError = newValue
        }
    }

    init(outputDevice: AudioOutputDevice) {
        self.outputDevice = outputDevice
    }

    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
        lock.lock()
        defer { lock.unlock() }
        if let error = _nextError {
            _nextError = nil
            throw error
        }
        let session = MockPassthroughSession(outputDevice: outputDevice)
        _createdSessions.append(session)
        return session
    }
}
