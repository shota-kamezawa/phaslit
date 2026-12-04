import CoreAudio
import Foundation
import Testing

@testable import PhaslitAudio

@Suite("InputMonitorAudioEngine Tests")
struct InputMonitorAudioEngineTests {
    @Test("Starts with default input device, tracks running state, and tears down cleanly on stop")
    func startAndStopLifecycle() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)

        let backend = MockInputMonitorBackend(outputDevice: speakers)
        let permission = MockMicrophonePermissionChecker(status: .authorized)
        let catalog = MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar)
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: permission,
            deviceCatalog: catalog
        )

        #expect(engine.state == .stopped)
        #expect(!engine.state.isRunning)
        #expect(!engine.state.isActive)
        #expect(engine.bufferSize == .default)
        #expect(engine.actualBufferFrameSize == nil)
        #expect(!engine.isUsingAggregateDevice)
        #expect(engine.levelSnapshot == .silent)
        #expect(engine.latencyMetrics == nil)
        #expect(engine.microphonePermissionStatus() == .authorized)
        #expect(engine.microphoneSettingsURL?.scheme == "x-apple.systempreferences")
        #expect(try engine.availableInputDevices() == [guitar])
        #expect(try engine.defaultInputDevice() == guitar)

        let output = try engine.start()
        #expect(output == speakers)
        #expect(engine.state == .running(inputDevice: guitar, outputDevice: speakers, bufferSize: .frames128))
        #expect(engine.state.isRunning)
        #expect(engine.state.activeInputDevice == guitar)
        #expect(engine.state.activeOutputDevice == speakers)
        #expect(engine.state.activeBufferSize == .frames128)
        #expect(engine.actualBufferFrameSize == 128)
        #expect(engine.isUsingAggregateDevice)
        #expect(backend.createdSessions.count == 1)
        #expect(backend.createdSessions[0].teardownCount == 0)

        engine.stop()
        #expect(engine.state == .stopped)
        #expect(engine.actualBufferFrameSize == nil)
        #expect(!engine.isUsingAggregateDevice)
        #expect(engine.levelSnapshot == .silent)
        #expect(engine.latencyMetrics == nil)
        #expect(backend.createdSessions[0].teardownCount == 1)

        // Repeated stop is safely idempotent.
        engine.stop()
        #expect(backend.createdSessions[0].teardownCount == 1)
    }

    @Test("Rejects start when microphone permission is not authorized and supports async permission request")
    func microphonePermissionEnforcementAndRequestFlow() async throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)
        let backend = MockInputMonitorBackend(outputDevice: speakers)
        let catalog = MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar)

        for unauthorizedStatus in [
            MicrophonePermissionStatus.notDetermined,
            MicrophonePermissionStatus.denied,
            MicrophonePermissionStatus.restricted,
        ] {
            let permission = MockMicrophonePermissionChecker(status: unauthorizedStatus)
            let engine = InputMonitorAudioEngine(
                backend: backend,
                permissionChecker: permission,
                deviceCatalog: catalog
            )
            #expect(throws: InputMonitorError.microphonePermissionDenied(status: unauthorizedStatus)) {
                try engine.start()
            }
            #expect(throws: InputMonitorError.microphonePermissionDenied(status: unauthorizedStatus)) {
                try engine.start(inputDeviceUID: guitar.uid)
            }
            #expect(engine.state == .stopped)
        }
        #expect(backend.createdSessions.isEmpty)

        // Requesting permission transitions .notDetermined -> .authorized and allows start.
        let permission = MockMicrophonePermissionChecker(
            status: .notDetermined,
            requestResult: .authorized
        )
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: permission,
            deviceCatalog: catalog
        )
        let granted = await engine.requestMicrophonePermission()
        #expect(granted == .authorized)
        #expect(permission.requestAccessCallCount == 1)

        _ = try engine.start()
        #expect(engine.state.isRunning)
        #expect(backend.createdSessions.count == 1)

        // Revoking permission tears down the active session when start is attempted again.
        permission.status = .denied
        #expect(throws: InputMonitorError.microphonePermissionDenied(status: .denied)) {
            try engine.start(inputDevice: guitar)
        }
        #expect(engine.state == .stopped)
        #expect(backend.createdSessions[0].teardownCount == 1)
    }

    @Test("Resolves devices by UID, switches input devices cleanly, and handles catalog or backend failures")
    func inputDeviceResolutionSwitchingAndErrors() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let usbMic = Self.makeInputDevice(
            id: 11,
            uid: "USB-Mic",
            name: "USB Condenser Mic",
            channels: 1,
            isDefault: false
        )
        // Same UID/ID as guitar -> single full-duplex device topology.
        let scarlettOutput = AudioOutputDevice(
            id: 10,
            uid: "Scarlett-2i2",
            name: "Scarlett 2i2",
            sampleRate: 48_000
        )

        let backend = MockInputMonitorBackend(outputDevice: scarlettOutput)
        let permission = MockMicrophonePermissionChecker(status: .authorized)
        let catalog = MockInputDeviceCatalog(devices: [guitar, usbMic], defaultDevice: nil)
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: permission,
            deviceCatalog: catalog
        )

        // Missing default input device throws .noDefaultInputDevice.
        #expect(throws: InputMonitorError.noDefaultInputDevice) {
            try engine.start()
        }

        // Unknown UID throws .inputDeviceUnavailable.
        #expect(throws: InputMonitorError.inputDeviceUnavailable(name: "missing-uid")) {
            try engine.start(inputDeviceUID: "missing-uid")
        }

        // Start by valid UID (single-device topology when input UID == output UID).
        _ = try engine.start(inputDeviceUID: guitar.uid)
        #expect(backend.createdSessions.count == 1)
        #expect(!engine.isUsingAggregateDevice)

        // Switching to the exact same running device is a glitch-free no-op.
        let sameOutput = try engine.switchInputDevice(to: guitar)
        #expect(sameOutput == scarlettOutput)
        #expect(backend.createdSessions.count == 1)
        #expect(backend.createdSessions[0].teardownCount == 0)

        // Switching to a different device tears down the previous session first and switches to aggregate topology.
        _ = try engine.switchInputDevice(to: usbMic)
        #expect(backend.createdSessions.count == 2)
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(backend.createdSessions[1].teardownCount == 0)
        #expect(engine.state.activeInputDevice == usbMic)
        #expect(engine.isUsingAggregateDevice)

        // Backend start failure tears down prior session and resets state to .stopped.
        backend.nextError = InputMonitorError.ioStartFailed(status: -50)
        #expect(throws: InputMonitorError.ioStartFailed(status: -50)) {
            try engine.switchInputDevice(to: guitar)
        }
        #expect(backend.createdSessions[1].teardownCount == 1)
        #expect(engine.state == .stopped)

        // Catalog errors are wrapped into InputMonitorError.
        catalog.nextError = AudioCaptureError.devicePropertyUnavailable(
            property: "kAudioHardwarePropertyDevices",
            status: -1
        )
        #expect(
            throws: InputMonitorError.devicePropertyUnavailable(
                property: "kAudioHardwarePropertyDevices",
                status: -1
            )
        ) {
            _ = try engine.availableInputDevices()
        }
    }

    @Test("Updates gain, channel routing, and mute lock-free without restarting the active session")
    func realtimeParameterUpdatesWithoutRestart() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)

        let backend = MockInputMonitorBackend(outputDevice: speakers)
        let permission = MockMicrophonePermissionChecker(status: .authorized)
        let catalog = MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar)
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: permission,
            deviceCatalog: catalog
        )

        _ = try engine.start(inputDevice: guitar)
        #expect(backend.createdSessions.count == 1)
        let sessionStore = try #require(backend.lastControlStore)
        #expect(sessionStore === engine.controlStore)

        // Immediate gain, routing, and mute changes reflect lock-free without tearing down the session.
        engine.setGain(1.5)
        engine.setChannelRouting(.ch2Mono)
        engine.setMuted(true)

        let realtime1 = try #require(sessionStore.tryLoadRealtime())
        #expect(realtime1.gain == 1.5)
        #expect(realtime1.channelRouting == .ch2Mono)
        #expect(realtime1.isMuted)
        #expect(realtime1.effectiveGain == 0.0)
        #expect(engine.parameters == realtime1)
        #expect(backend.createdSessions.count == 1)
        #expect(backend.createdSessions[0].teardownCount == 0)

        // Full parameter replacement also propagates lock-free and clamps out-of-range gain.
        engine.updateParameters(
            InputMonitorParameters(gain: 99.0, channelRouting: .ch1And2Stereo, isMuted: false)
        )
        let realtime2 = try #require(sessionStore.tryLoadRealtime())
        #expect(realtime2.gain == InputMonitorParameters.gainRange.upperBound)
        #expect(realtime2.channelRouting == .ch1And2Stereo)
        #expect(!realtime2.isMuted)
        #expect(backend.createdSessions.count == 1)
    }

    @Test("Switches buffer sizes cleanly, updates latency metrics, and rolls back on failure")
    func bufferSizeSwitchingAndRollback() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)

        let backend = MockInputMonitorBackend(outputDevice: speakers)
        let permission = MockMicrophonePermissionChecker(status: .authorized)
        let catalog = MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar)
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: permission,
            deviceCatalog: catalog,
            bufferSize: .frames256
        )

        // Updating buffer size while stopped stores the preset without starting a session.
        #expect(engine.bufferSize == .frames256)
        try engine.setBufferSize(.frames64)
        #expect(engine.bufferSize == .frames64)
        #expect(backend.createdSessions.isEmpty)

        // Setting the same preset is a no-op.
        try engine.setBufferSize(.frames64)
        #expect(backend.createdSessions.isEmpty)

        // Start running at 64 frames.
        _ = try engine.start(inputDevice: guitar)
        #expect(backend.createdSessions.count == 1)
        #expect(engine.actualBufferFrameSize == 64)
        let metrics64 = try #require(engine.latencyMetrics)
        #expect(metrics64.ioBufferFrameSize == 64)

        // Switch to 512 frames while running -> tears down 64-frame session, starts 512-frame session.
        try engine.setBufferSize(.frames512)
        #expect(backend.createdSessions.count == 2)
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(backend.createdSessions[1].teardownCount == 0)
        #expect(engine.bufferSize == .frames512)
        #expect(engine.actualBufferFrameSize == 512)
        let metrics512 = try #require(engine.latencyMetrics)
        #expect(metrics512.ioBufferFrameSize == 512)
        #expect(metrics512.totalRoundTripLatencySeconds > metrics64.totalRoundTripLatencySeconds)

        // Failed buffer size switch rolls back bufferSize to previous preset and leaves engine stopped.
        backend.nextError = InputMonitorError.ioProcCreationFailed(status: -1)
        #expect(throws: InputMonitorError.ioProcCreationFailed(status: -1)) {
            try engine.setBufferSize(.frames128)
        }
        #expect(engine.bufferSize == .frames512)
        #expect(engine.state == .stopped)
        #expect(backend.createdSessions[1].teardownCount == 1)
        #expect(engine.latencyMetrics == nil)
    }

    @Test("Exposes live level snapshot and latency metrics while running and tears down automatically on deinit")
    func levelLatencyReportingAndDeinitCleanup() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)

        let backend = MockInputMonitorBackend(outputDevice: speakers)
        let permission = MockMicrophonePermissionChecker(status: .authorized)
        let catalog = MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar)

        do {
            let engine = InputMonitorAudioEngine(
                backend: backend,
                permissionChecker: permission,
                deviceCatalog: catalog
            )
            _ = try engine.start(inputDevice: guitar)
            let session = try #require(backend.createdSessions.first)

            let liveLevel = InputMonitorLevelSnapshot(
                leftPeak: 0.85,
                rightPeak: 0.85,
                leftRMS: 0.5,
                rightRMS: 0.5,
                isClipping: false,
                frameCount: 128
            )
            session.levelSnapshot = liveLevel
            #expect(engine.levelSnapshot == liveLevel)

            let liveMetrics = InputMonitorLatencyMetrics(
                inputDeviceLatencySeconds: 0.001,
                audioIOBufferLatencySeconds: 0.006,
                outputDeviceLatencySeconds: 0.002,
                sampleRate: 48_000,
                ioBufferFrameSize: 128,
                isAggregateDevice: true,
                isMeasured: true
            )
            session.latencyMetrics = liveMetrics
            #expect(engine.latencyMetrics == liveMetrics)
            #expect(abs((engine.latencyMetrics?.totalRoundTripLatencyMilliseconds ?? 0) - 9.0) < 1e-6)
        }

        // Engine deallocation automatically tears down the active session.
        #expect(backend.createdSessions.count == 1)
        #expect(backend.createdSessions[0].teardownCount == 1)
    }

    @Test("Runs independently in parallel alongside ProcessTapAudioEngine without interference")
    func independentParallelCoexistenceWithProcessTapEngine() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)

        let monitorBackend = MockInputMonitorBackend(outputDevice: speakers)
        let monitorEngine = InputMonitorAudioEngine(
            backend: monitorBackend,
            permissionChecker: MockMicrophonePermissionChecker(status: .authorized),
            deviceCatalog: MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar)
        )

        let processTapBackend = StubPassthroughBackend(outputDevice: speakers)
        let processTapEngine = ProcessTapAudioEngine(backend: processTapBackend)

        // Start both engines simultaneously.
        _ = try processTapEngine.start(source: .systemAudio)
        _ = try monitorEngine.start(inputDevice: guitar)
        #expect(processTapEngine.state.isRunning)
        #expect(monitorEngine.state.isRunning)

        // Stopping ProcessTapAudioEngine leaves InputMonitorAudioEngine running unaffected.
        processTapEngine.stop()
        #expect(!processTapEngine.state.isRunning)
        #expect(monitorEngine.state.isRunning)
        #expect(monitorBackend.createdSessions[0].teardownCount == 0)

        // Restarting ProcessTapAudioEngine and stopping InputMonitorAudioEngine leaves ProcessTap running.
        _ = try processTapEngine.start(source: .systemAudio)
        monitorEngine.stop()
        #expect(processTapEngine.state.isRunning)
        #expect(!monitorEngine.state.isRunning)
        #expect(monitorBackend.createdSessions[0].teardownCount == 1)

        processTapEngine.stop()
    }

    // MARK: - Helpers

    private static func makeInputDevice(
        id: AudioDeviceID,
        uid: String,
        name: String,
        channels: Int = 2,
        sampleRate: Double = 48_000,
        transportType: AudioDeviceTransportType = .usb,
        isDefault: Bool = false
    ) -> AudioInputDevice {
        AudioInputDevice(
            id: id,
            uid: uid,
            name: name,
            inputChannelCount: channels,
            sampleRate: sampleRate,
            transportType: transportType,
            isDefault: isDefault
        )
    }
}

// MARK: - Mocks

private final class MockMicrophonePermissionChecker: MicrophonePermissionChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var _status: MicrophonePermissionStatus
    private var _requestResult: MicrophonePermissionStatus
    private var _requestAccessCallCount = 0

    var status: MicrophonePermissionStatus {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _status
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _status = newValue
        }
    }

    var requestAccessCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _requestAccessCallCount
    }

    init(
        status: MicrophonePermissionStatus,
        requestResult: MicrophonePermissionStatus? = nil
    ) {
        self._status = status
        self._requestResult = requestResult ?? status
    }

    func checkStatus() -> MicrophonePermissionStatus {
        status
    }

    func requestAccess() async -> MicrophonePermissionStatus {
        lock.withLock {
            _requestAccessCallCount += 1
            _status = _requestResult
            return _status
        }
    }

    var systemSettingsURL: URL? {
        URL(string: AVFoundationMicrophonePermissionChecker.microphonePrivacySettingsURLString)
    }
}

private final class MockInputDeviceCatalog: AudioInputDeviceCataloging, @unchecked Sendable {
    private let lock = NSLock()
    private var _devices: [AudioInputDevice]
    private var _defaultDevice: AudioInputDevice?
    private var _nextError: (any Error)?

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

    init(devices: [AudioInputDevice], defaultDevice: AudioInputDevice?) {
        self._devices = devices
        self._defaultDevice = defaultDevice
    }

    func fetchInputDevices() throws -> [AudioInputDevice] {
        lock.lock()
        defer { lock.unlock() }
        if let error = _nextError {
            _nextError = nil
            throw error
        }
        return _devices
    }

    func fetchDefaultInputDevice() throws -> AudioInputDevice? {
        lock.lock()
        defer { lock.unlock() }
        if let error = _nextError {
            _nextError = nil
            throw error
        }
        return _defaultDevice
    }
}

private final class MockInputMonitorSession: InputMonitorSession, @unchecked Sendable {
    let inputDevice: AudioInputDevice
    let outputDevice: AudioOutputDevice
    let requestedBufferSize: InputMonitorBufferSize
    let actualBufferFrameSize: UInt32
    let isAggregateDevice: Bool

    private let lock = NSLock()
    private var _levelSnapshot: InputMonitorLevelSnapshot = .silent
    private var _latencyMetrics: InputMonitorLatencyMetrics?
    private var _teardownCount = 0

    var levelSnapshot: InputMonitorLevelSnapshot {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _levelSnapshot
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _levelSnapshot = newValue
        }
    }

    var latencyMetrics: InputMonitorLatencyMetrics? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _latencyMetrics
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _latencyMetrics = newValue
        }
    }

    var teardownCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _teardownCount
    }

    init(
        inputDevice: AudioInputDevice,
        outputDevice: AudioOutputDevice,
        bufferSize: InputMonitorBufferSize,
        actualBufferFrameSize: UInt32
    ) {
        self.inputDevice = inputDevice
        self.outputDevice = outputDevice
        self.requestedBufferSize = bufferSize
        self.actualBufferFrameSize = actualBufferFrameSize
        self.isAggregateDevice = AggregateDeviceConfiguration.requiresAggregateDevice(
            inputDeviceUID: inputDevice.uid,
            outputDeviceUID: outputDevice.uid
        )
        let rate = outputDevice.sampleRate > 0 ? outputDevice.sampleRate : 48_000.0
        self._latencyMetrics = AudioLatencyCalculator.inputMonitorMetrics(
            sampleRate: rate,
            halInfo: CoreAudioDeviceLatencyInfo(
                sampleRate: rate,
                bufferFrameSize: actualBufferFrameSize,
                inputDeviceLatency: 40,
                inputSafetyOffset: 16,
                inputStreamLatency: 0,
                outputDeviceLatency: 48,
                outputSafetyOffset: 16,
                outputStreamLatency: 0
            ),
            isAggregateDevice: self.isAggregateDevice,
            measuredSnapshot: nil
        )
    }

    func teardown() {
        lock.lock()
        _teardownCount += 1
        lock.unlock()
    }
}

private final class MockInputMonitorBackend: InputMonitorBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _outputDevice: AudioOutputDevice
    private var _createdSessions: [MockInputMonitorSession] = []
    private var _lastControlStore: InputMonitorControlStore?
    private var _nextError: (any Error)?

    var createdSessions: [MockInputMonitorSession] {
        lock.lock()
        defer { lock.unlock() }
        return _createdSessions
    }

    var lastControlStore: InputMonitorControlStore? {
        lock.lock()
        defer { lock.unlock() }
        return _lastControlStore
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
        self._outputDevice = outputDevice
    }

    func startSession(
        inputDevice: AudioInputDevice,
        bufferSize: InputMonitorBufferSize,
        controlStore: InputMonitorControlStore
    ) throws -> any InputMonitorSession {
        lock.lock()
        defer { lock.unlock() }
        if let error = _nextError {
            _nextError = nil
            throw error
        }
        _lastControlStore = controlStore
        let session = MockInputMonitorSession(
            inputDevice: inputDevice,
            outputDevice: _outputDevice,
            bufferSize: bufferSize,
            actualBufferFrameSize: bufferSize.rawValue
        )
        _createdSessions.append(session)
        return session
    }
}

private final class StubPassthroughSession: AudioPassthroughSession, @unchecked Sendable {
    let outputDevice: AudioOutputDevice

    init(outputDevice: AudioOutputDevice) {
        self.outputDevice = outputDevice
    }

    func teardown() {}
}

private final class StubPassthroughBackend: AudioPassthroughBackend, @unchecked Sendable {
    private let outputDevice: AudioOutputDevice

    init(outputDevice: AudioOutputDevice) {
        self.outputDevice = outputDevice
    }

    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
        StubPassthroughSession(outputDevice: outputDevice)
    }
}
