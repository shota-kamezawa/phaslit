import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitFilePlayback
import PhaslitInputMonitor
import PhaslitLiveCapture
import Testing

@testable import PhaslitApplication

@Suite("InputMonitor Parallel Operation Tests")
struct InputMonitorParallelOperationTests {
    @Test("Runs independently in parallel alongside ProcessTapAudioEngine without interference")
    func independentParallelCoexistenceWithProcessTapEngine() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)

        let monitorBackend = ParallelMockInputMonitorBackend(outputDevice: speakers)
        let monitorEngine = InputMonitorAudioEngine(
            backend: monitorBackend,
            permissionChecker: ParallelMockMicrophonePermissionChecker(status: .authorized),
            deviceCatalog: ParallelMockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar)
        )

        let processTapBackend = ParallelStubPassthroughBackend(outputDevice: speakers)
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

    @Test("Coexists across stopped, ProcessTap, and file playback modes with concurrent output switches")
    func independentCoexistenceAcrossAllModesAndConcurrentReconfiguration() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)
        let headphones = AudioOutputDevice(id: 30, uid: "Headphones", name: "Headphones", sampleRate: 48_000)
        let musicProcess = AudioProcess(
            id: 501,
            pid: 9_001,
            bundleID: "com.example.Player",
            name: "Audio Player",
            isRunning: true,
            isRunningOutput: true
        )

        let monitorBackend = ParallelMockInputMonitorBackend(outputDevice: speakers)
        let monitorSessionFactory = ParallelMockInputMonitorSessionMonitorFactory()
        let observedOutput = ParallelLockedBox<AudioOutputDevice?>(speakers)
        let monitorEngine = InputMonitorAudioEngine(
            backend: monitorBackend,
            permissionChecker: ParallelMockMicrophonePermissionChecker(status: .authorized),
            deviceCatalog: ParallelMockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar),
            monitorFactory: monitorSessionFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0,
            currentOutputDeviceProvider: { observedOutput.value }
        )

        let liveBackend = ParallelStubPassthroughBackend(outputDevice: speakers)
        let liveMonitorFactory = ParallelStubPassthroughSessionMonitorFactory()
        let liveEngine = ProcessTapAudioEngine(
            backend: liveBackend,
            monitorFactory: liveMonitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0,
            currentOutputDeviceProvider: { observedOutput.value }
        )
        let fileBackend = MockFilePlaybackBackend()
        let fileEngine = AudioFilePlaybackEngine(backend: fileBackend)
        let coordinator = AudioInputCoordinator(liveEngine: liveEngine, fileEngine: fileEngine)

        // 1. Phaslit stopped: input monitor starts and runs independently.
        _ = try monitorEngine.start(inputDevice: guitar)
        #expect(coordinator.liveEngine.state == .stopped)
        #expect(coordinator.fileEngine.state == .idle)
        #expect(monitorEngine.state.isRunning)

        // 2. Start ProcessTap (.systemAudio) alongside active input monitor.
        _ = try coordinator.startLiveCapture(source: .systemAudio)
        #expect(coordinator.liveEngine.state.isRunning)
        #expect(monitorEngine.state.isRunning)
        #expect(monitorBackend.createdSessions[0].teardownCount == 0)

        // 3. Concurrent default output switch triggers safe reconfiguration in BOTH engines without interference.
        let bothReconfigured = DispatchGroup()
        bothReconfigured.enter()
        bothReconfigured.enter()
        monitorEngine.setEventHandler { event in
            if case .reconfigured = event {
                bothReconfigured.leave()
            }
        }
        liveEngine.setEventHandler { event in
            if case .reconfigured = event {
                bothReconfigured.leave()
            }
        }

        monitorBackend.outputDevice = headphones
        liveBackend.outputDevice = headphones
        observedOutput.value = headphones
        monitorSessionFactory.monitors[0].emit(.defaultOutputDeviceChanged)
        liveMonitorFactory.monitors[0].emit(.defaultOutputDeviceChanged)

        #expect(bothReconfigured.wait(timeout: .now() + 2.0) == .success)
        #expect(monitorEngine.state == .running(inputDevice: guitar, outputDevice: headphones, bufferSize: .frames128))
        #expect(liveEngine.state == .running(source: .systemAudio, outputDevice: headphones))

        // 4. Switch live capture to a specific process, then switch to local file playback & transport operations.
        _ = try coordinator.startLiveCapture(source: .process(musicProcess))
        #expect(monitorEngine.state.isRunning)

        _ = try coordinator.loadAudioFile(at: URL(fileURLWithPath: "/tmp/backing-track.wav"))
        try coordinator.playFile()
        coordinator.setFilePlaybackRate(0.8)
        try coordinator.seekFile(to: 2.0)
        coordinator.pauseFile()
        try coordinator.playFile()
        #expect(coordinator.fileEngine.state.isPlaying)
        #expect(coordinator.liveEngine.state == .stopped)
        #expect(monitorEngine.state.isRunning)
        #expect(monitorBackend.createdSessions.last?.teardownCount == 0)

        // 5. Stopping / shutting down AudioInputCoordinator leaves InputMonitorAudioEngine running unaffected.
        coordinator.stopAll()
        coordinator.shutdown()
        #expect(monitorEngine.state.isRunning)
        #expect(monitorBackend.createdSessions.last?.teardownCount == 0)

        // 6. Verify temporary Private Aggregate Device UIDs for ProcessTap and InputMonitor are distinct
        //    and both excluded from AudioInputDeviceCatalog.
        let tapDesc = AggregateDeviceConfiguration.makeDescription(
            outputDeviceUID: headphones.uid,
            tapUID: "tap-uid-1"
        )
        let monitorDesc = AggregateDeviceConfiguration.makeInputMonitorDescription(
            inputDeviceUID: guitar.uid,
            outputDeviceUID: headphones.uid
        )
        let tapAggUID = try #require(tapDesc[kAudioAggregateDeviceUIDKey] as? String)
        let monitorAggUID = try #require(monitorDesc[kAudioAggregateDeviceUIDKey] as? String)
        #expect(tapAggUID != monitorAggUID)
        #expect(tapAggUID.hasPrefix(AggregateDeviceConfiguration.processTapAggregateUIDPrefix))
        #expect(monitorAggUID.hasPrefix(AggregateDeviceConfiguration.inputMonitorAggregateUIDPrefix))
        let catalogFiltered = AudioInputDeviceCatalog.buildDeviceList(
            from: [
                RawAudioInputDeviceDescriptor(
                    id: 901, uid: tapAggUID, name: "Tap Agg", inputChannelCount: 2, sampleRate: 48_000
                ),
                RawAudioInputDeviceDescriptor(
                    id: 902, uid: monitorAggUID, name: "Monitor Agg", inputChannelCount: 2, sampleRate: 48_000
                ),
            ],
            defaultDeviceID: nil
        )
        #expect(catalogFiltered.isEmpty)

        monitorEngine.stop()
        #expect(monitorEngine.state == .stopped)
        #expect(monitorBackend.createdSessions.last?.teardownCount == 1)
    }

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

// MARK: - Test Doubles

private final class ParallelMockMicrophonePermissionChecker: MicrophonePermissionChecking, @unchecked Sendable {
    private let status: MicrophonePermissionStatus

    init(status: MicrophonePermissionStatus) {
        self.status = status
    }

    func checkStatus() -> MicrophonePermissionStatus {
        status
    }

    func requestAccess() async -> MicrophonePermissionStatus {
        status
    }

    var systemSettingsURL: URL? {
        URL(string: AVFoundationMicrophonePermissionChecker.microphonePrivacySettingsURLString)
    }
}

private final class ParallelMockInputDeviceCatalog: AudioInputDeviceCataloging, @unchecked Sendable {
    private let devices: [AudioInputDevice]
    private let defaultDevice: AudioInputDevice?

    init(devices: [AudioInputDevice], defaultDevice: AudioInputDevice?) {
        self.devices = devices
        self.defaultDevice = defaultDevice
    }

    func fetchInputDevices() throws -> [AudioInputDevice] {
        devices
    }

    func fetchDefaultInputDevice() throws -> AudioInputDevice? {
        defaultDevice
    }
}

private final class ParallelMockInputMonitorSession: InputMonitorSession, @unchecked Sendable {
    let inputDevice: AudioInputDevice
    let outputDevice: AudioOutputDevice
    let requestedBufferSize: InputMonitorBufferSize
    let actualBufferFrameSize: UInt32
    let isAggregateDevice: Bool
    var latencyMetrics: InputMonitorLatencyMetrics?
    var levelSnapshot: InputMonitorLevelSnapshot = .silent

    private let lock = NSLock()
    private var _teardownCount = 0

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
    }

    func teardown() {
        lock.lock()
        _teardownCount += 1
        lock.unlock()
    }
}

private final class ParallelMockInputMonitorBackend: InputMonitorBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _outputDevice: AudioOutputDevice
    private var _createdSessions: [ParallelMockInputMonitorSession] = []

    var outputDevice: AudioOutputDevice {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _outputDevice
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _outputDevice = newValue
        }
    }

    var createdSessions: [ParallelMockInputMonitorSession] {
        lock.lock()
        defer { lock.unlock() }
        return _createdSessions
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
        let session = ParallelMockInputMonitorSession(
            inputDevice: inputDevice,
            outputDevice: _outputDevice,
            bufferSize: bufferSize,
            actualBufferFrameSize: bufferSize.rawValue
        )
        _createdSessions.append(session)
        return session
    }
}

private final class ParallelLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        self.storage = value
    }

    var value: Value {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            storage = newValue
        }
    }
}

private final class ParallelMockInputMonitorSessionMonitor: InputMonitorSessionMonitoring, @unchecked Sendable {
    private let onEvent: @Sendable (InputMonitorSessionMonitorEvent) -> Void

    init(onEvent: @escaping @Sendable (InputMonitorSessionMonitorEvent) -> Void) {
        self.onEvent = onEvent
    }

    func emit(_ event: InputMonitorSessionMonitorEvent) {
        onEvent(event)
    }

    func stop() {}
}

private final class ParallelMockInputMonitorSessionMonitorFactory: InputMonitorSessionMonitorFactory,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var _monitors: [ParallelMockInputMonitorSessionMonitor] = []

    var monitors: [ParallelMockInputMonitorSessionMonitor] {
        lock.lock()
        defer { lock.unlock() }
        return _monitors
    }

    func startMonitoring(
        inputDevice: AudioInputDevice,
        outputDevice: AudioOutputDevice,
        onEvent: @escaping @Sendable (InputMonitorSessionMonitorEvent) -> Void
    ) -> any InputMonitorSessionMonitoring {
        let monitor = ParallelMockInputMonitorSessionMonitor(onEvent: onEvent)
        lock.lock()
        _monitors.append(monitor)
        lock.unlock()
        return monitor
    }
}

private final class ParallelStubPassthroughSessionMonitor: AudioSessionMonitoring, @unchecked Sendable {
    private let onEvent: @Sendable (AudioSessionMonitorEvent) -> Void

    init(onEvent: @escaping @Sendable (AudioSessionMonitorEvent) -> Void) {
        self.onEvent = onEvent
    }

    func emit(_ event: AudioSessionMonitorEvent) {
        onEvent(event)
    }

    func stop() {}
}

private final class ParallelStubPassthroughSessionMonitorFactory: AudioSessionMonitorFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var _monitors: [ParallelStubPassthroughSessionMonitor] = []

    var monitors: [ParallelStubPassthroughSessionMonitor] {
        lock.lock()
        defer { lock.unlock() }
        return _monitors
    }

    func startMonitoring(
        source: AudioCaptureSource,
        outputDevice: AudioOutputDevice,
        onEvent: @escaping @Sendable (AudioSessionMonitorEvent) -> Void
    ) -> any AudioSessionMonitoring {
        let monitor = ParallelStubPassthroughSessionMonitor(onEvent: onEvent)
        lock.lock()
        _monitors.append(monitor)
        lock.unlock()
        return monitor
    }
}

private final class ParallelStubPassthroughSession: AudioPassthroughSession, @unchecked Sendable {
    let outputDevice: AudioOutputDevice

    init(outputDevice: AudioOutputDevice) {
        self.outputDevice = outputDevice
    }

    func teardown() {}
}

private final class ParallelStubPassthroughBackend: AudioPassthroughBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _outputDevice: AudioOutputDevice

    var outputDevice: AudioOutputDevice {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _outputDevice
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _outputDevice = newValue
        }
    }

    init(outputDevice: AudioOutputDevice) {
        self._outputDevice = outputDevice
    }

    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
        ParallelStubPassthroughSession(outputDevice: outputDevice)
    }
}
