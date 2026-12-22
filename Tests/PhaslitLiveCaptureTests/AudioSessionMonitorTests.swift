import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import Testing

@testable import PhaslitLiveCapture

@Suite("AudioSessionMonitor Tests")
struct AudioSessionMonitorTests {
    private static let sampleOutputDevice = AudioOutputDevice(
        id: 202,
        uid: "BuiltInSpeakers",
        name: "MacBook Speakers",
        sampleRate: 48_000
    )

    private static let sampleProcess = AudioProcess(
        id: 505,
        pid: 42_000,
        bundleID: "com.example.player",
        name: "Example Player",
        isRunning: true,
        isRunningOutput: true
    )

    @Test("System audio monitor registers four output listeners, dispatches events, and stops idempotently")
    func systemAudioMonitorDispatchesEventsAndStopsIdempotently() {
        let halBackend = MockLiveCaptureHALListenerBackend()
        let state = MockSessionQueryState(aliveDeviceIDs: [202], sampleRates: [202: 48_000])
        let exitFactory = MockProcessExitMonitorFactory()
        let recorder = SessionMonitorEventRecorder()

        let factory = CoreAudioSessionMonitorFactory(
            listenerBackend: halBackend,
            query: state.query,
            processExitMonitorFactory: exitFactory
        )
        let monitor = factory.startMonitoring(
            source: .systemAudio,
            outputDevice: Self.sampleOutputDevice
        ) { event in
            recorder.record(event)
        }

        #expect(halBackend.activeCount == 4)
        #expect(exitFactory.createdMonitors.isEmpty)
        #expect(
            halBackend.hasListener(
                objectID: AudioObjectID(kAudioObjectSystemObject),
                selector: kAudioHardwarePropertyDefaultOutputDevice,
                scope: kAudioObjectPropertyScopeGlobal
            )
        )
        #expect(
            halBackend.hasListener(
                objectID: 202,
                selector: kAudioDevicePropertyNominalSampleRate,
                scope: kAudioObjectPropertyScopeGlobal
            )
        )
        #expect(
            halBackend.hasListener(
                objectID: 202,
                selector: kAudioDevicePropertyDeviceIsAlive,
                scope: kAudioObjectPropertyScopeGlobal
            )
        )
        #expect(
            halBackend.hasListener(
                objectID: 202,
                selector: kAudioDevicePropertyStreamConfiguration,
                scope: kAudioDevicePropertyScopeOutput
            )
        )

        // Alive liveness notification must not emit disconnect.
        halBackend.fire(objectID: 202, selector: kAudioDevicePropertyDeviceIsAlive)
        #expect(recorder.events.isEmpty)

        halBackend.fire(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice
        )
        state.setSampleRate(96_000, for: 202)
        halBackend.fire(objectID: 202, selector: kAudioDevicePropertyNominalSampleRate)
        state.setSampleRate(nil, for: 202)
        halBackend.fire(objectID: 202, selector: kAudioDevicePropertyNominalSampleRate)
        halBackend.fire(
            objectID: 202,
            selector: kAudioDevicePropertyStreamConfiguration,
            scope: kAudioDevicePropertyScopeOutput
        )
        state.markDeviceDead(202)
        halBackend.fire(objectID: 202, selector: kAudioDevicePropertyDeviceIsAlive)

        #expect(
            recorder.events == [
                .defaultOutputDeviceChanged,
                .outputDeviceSampleRateChanged(deviceID: 202, sampleRate: 96_000),
                .outputDeviceSampleRateChanged(deviceID: 202, sampleRate: 0),
                .outputDeviceConfigurationChanged(deviceID: 202),
                .outputDeviceDisconnected(deviceID: 202),
            ]
        )

        monitor.stop()
        monitor.stop()
        #expect(halBackend.activeCount == 0)
        #expect(halBackend.removedCount == 4)
    }

    @Test("Process monitor deduplicates termination across DispatchSource and HAL process list notifications")
    func processMonitorDeduplicatesTermination() {
        let halBackend = MockLiveCaptureHALListenerBackend()
        let state = MockSessionQueryState(
            aliveDeviceIDs: [202],
            sampleRates: [202: 48_000],
            alivePIDs: [42_000],
            halProcessPIDs: [505: 42_000]
        )
        let exitFactory = MockProcessExitMonitorFactory()
        let recorder = SessionMonitorEventRecorder()

        let factory = CoreAudioSessionMonitorFactory(
            listenerBackend: halBackend,
            query: state.query,
            processExitMonitorFactory: exitFactory
        )
        let monitor = factory.startMonitoring(
            source: .process(Self.sampleProcess),
            outputDevice: Self.sampleOutputDevice
        ) { event in
            recorder.record(event)
        }

        #expect(halBackend.activeCount == 5)
        #expect(exitFactory.createdMonitors.count == 1)
        #expect(exitFactory.createdMonitors[0].pid == 42_000)

        // While process is alive and present in HAL, process list updates emit nothing.
        halBackend.fire(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyProcessObjectList
        )
        #expect(recorder.events.isEmpty)

        // Process disappears from HAL -> emits termination once.
        state.removeHALProcess(505)
        halBackend.fire(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyProcessObjectList
        )
        // Subsequent kqueue exit callback and another HAL update must be deduplicated.
        exitFactory.createdMonitors[0].triggerExit()
        state.markProcessDead(42_000)
        halBackend.fire(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyProcessObjectList
        )

        #expect(recorder.events == [.targetProcessTerminated(Self.sampleProcess)])

        monitor.stop()
        #expect(halBackend.activeCount == 0)
        #expect(exitFactory.createdMonitors[0].cancelCount == 1)
    }

    @Test("Process monitor detects target process already terminated during startup race")
    func detectsAlreadyTerminatedProcessAtStart() {
        let halBackend = MockLiveCaptureHALListenerBackend()
        let state = MockSessionQueryState(
            aliveDeviceIDs: [202],
            sampleRates: [202: 48_000],
            alivePIDs: [],
            halProcessPIDs: [:]
        )
        let exitFactory = MockProcessExitMonitorFactory()
        let queue = DispatchQueue(label: "test.session-monitor.startup-race")
        let recorder = SessionMonitorEventRecorder()

        let monitor = CoreAudioSessionMonitor(
            source: .process(Self.sampleProcess),
            outputDevice: Self.sampleOutputDevice,
            listenerBackend: halBackend,
            query: state.query,
            processExitMonitorFactory: exitFactory,
            queue: queue
        ) { event in
            recorder.record(event)
        }
        monitor.start()
        queue.sync {}

        #expect(recorder.events == [.targetProcessTerminated(Self.sampleProcess)])

        monitor.stop()
        #expect(halBackend.activeCount == 0)
        #expect(exitFactory.createdMonitors.count == 1)
        #expect(exitFactory.createdMonitors[0].cancelCount == 1)
    }

    @Test("Duplicate start is ignored, stop suppresses late callbacks, and deinit cleans up")
    func duplicateStartLateCallbacksAndDeinitCleanup() {
        let halBackend = MockLiveCaptureHALListenerBackend()
        let state = MockSessionQueryState(
            aliveDeviceIDs: [202],
            sampleRates: [202: 48_000],
            alivePIDs: [42_000],
            halProcessPIDs: [505: 42_000]
        )
        let exitFactory = MockProcessExitMonitorFactory()
        let recorder = SessionMonitorEventRecorder()

        var monitor: CoreAudioSessionMonitor? = CoreAudioSessionMonitor(
            source: .process(Self.sampleProcess),
            outputDevice: Self.sampleOutputDevice,
            listenerBackend: halBackend,
            query: state.query,
            processExitMonitorFactory: exitFactory
        ) { event in
            recorder.record(event)
        }

        monitor?.start()
        monitor?.start()
        #expect(halBackend.activeCount == 5)
        #expect(exitFactory.createdMonitors.count == 1)

        // Capture a late handler before stopping and invoke it after stop.
        let capturedDefaultOutputHandler = halBackend.handler(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice
        )
        let exitMonitor = exitFactory.createdMonitors[0]

        monitor = nil
        #expect(halBackend.activeCount == 0)
        #expect(exitMonitor.cancelCount == 1)

        capturedDefaultOutputHandler?()
        exitMonitor.triggerExit()
        #expect(recorder.events.isEmpty)
    }

    @Test("Stop racing with start rolls back all listeners and cancels process exit monitor")
    func stopDuringStartRollsBackResources() {
        let halBackend = MockLiveCaptureHALListenerBackend()
        let state = MockSessionQueryState(
            aliveDeviceIDs: [202],
            sampleRates: [202: 48_000],
            alivePIDs: [42_000],
            halProcessPIDs: [505: 42_000]
        )
        let exitFactory = MockProcessExitMonitorFactory()
        let recorder = SessionMonitorEventRecorder()

        let monitor = CoreAudioSessionMonitor(
            source: .process(Self.sampleProcess),
            outputDevice: Self.sampleOutputDevice,
            listenerBackend: halBackend,
            query: state.query,
            processExitMonitorFactory: exitFactory
        ) { event in
            recorder.record(event)
        }

        // Trigger stop() mid-registration when the third listener is added.
        halBackend.onAddListener = { count in
            if count == 3 {
                monitor.stop()
            }
        }

        monitor.start()

        #expect(halBackend.activeCount == 0)
        #expect(halBackend.removedCount == 5)
        #expect(exitFactory.createdMonitors.count == 1)
        #expect(exitFactory.createdMonitors[0].cancelCount == 1)
        #expect(recorder.events.isEmpty)

        // A subsequent start() after stop() must remain a no-op.
        monitor.start()
        #expect(halBackend.activeCount == 0)
    }

    @Test("Live process liveness check handles current PID and invalid PIDs safely")
    func liveProcessLivenessCheck() {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        #expect(CoreAudioSessionMonitorQuery.liveIsProcessAlive(currentPID))
        #expect(!CoreAudioSessionMonitorQuery.liveIsProcessAlive(0))
        #expect(!CoreAudioSessionMonitorQuery.liveIsProcessAlive(-1))
        #expect(!CoreAudioSessionMonitorQuery.liveIsProcessAlive(pid_t.max))
    }

    @Test("NoOpAudioSessionMonitorFactory returns an idempotent monitor")
    func noOpFactoryIsIdempotent() {
        let factory = NoOpAudioSessionMonitorFactory()
        let monitor = factory.startMonitoring(
            source: .systemAudio,
            outputDevice: Self.sampleOutputDevice
        ) { _ in }
        monitor.stop()
        monitor.stop()

        let pinnedMonitor = factory.startMonitoring(
            source: .systemAudio,
            outputDevice: Self.sampleOutputDevice,
            followDefaultOutputDevice: false
        ) { _ in }
        pinnedMonitor.stop()
    }

    @Test("Explicit output monitor skips default output listener while observing active device events")
    func pinnedOutputMonitorSkipsDefaultOutputListener() {
        let halBackend = MockLiveCaptureHALListenerBackend()
        let state = MockSessionQueryState(aliveDeviceIDs: [202], sampleRates: [202: 48_000])
        let exitFactory = MockProcessExitMonitorFactory()
        let recorder = SessionMonitorEventRecorder()

        let factory = CoreAudioSessionMonitorFactory(
            listenerBackend: halBackend,
            query: state.query,
            processExitMonitorFactory: exitFactory
        )
        let monitor = factory.startMonitoring(
            source: .systemAudio,
            outputDevice: Self.sampleOutputDevice,
            followDefaultOutputDevice: false
        ) { event in
            recorder.record(event)
        }

        #expect(halBackend.activeCount == 3)
        #expect(
            !halBackend.hasListener(
                objectID: AudioObjectID(kAudioObjectSystemObject),
                selector: kAudioHardwarePropertyDefaultOutputDevice,
                scope: kAudioObjectPropertyScopeGlobal
            )
        )
        #expect(
            halBackend.hasListener(
                objectID: 202,
                selector: kAudioDevicePropertyNominalSampleRate,
                scope: kAudioObjectPropertyScopeGlobal
            )
        )
        #expect(
            halBackend.hasListener(
                objectID: 202,
                selector: kAudioDevicePropertyDeviceIsAlive,
                scope: kAudioObjectPropertyScopeGlobal
            )
        )
        #expect(
            halBackend.hasListener(
                objectID: 202,
                selector: kAudioDevicePropertyStreamConfiguration,
                scope: kAudioDevicePropertyScopeOutput
            )
        )

        // Firing default output change does nothing because no listener is registered.
        halBackend.fire(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice
        )
        #expect(recorder.events.isEmpty)

        // Active device events still fire normally.
        state.setSampleRate(96_000, for: 202)
        halBackend.fire(objectID: 202, selector: kAudioDevicePropertyNominalSampleRate)
        halBackend.fire(
            objectID: 202,
            selector: kAudioDevicePropertyStreamConfiguration,
            scope: kAudioDevicePropertyScopeOutput
        )
        state.markDeviceDead(202)
        halBackend.fire(objectID: 202, selector: kAudioDevicePropertyDeviceIsAlive)

        #expect(
            recorder.events == [
                .outputDeviceSampleRateChanged(deviceID: 202, sampleRate: 96_000),
                .outputDeviceConfigurationChanged(deviceID: 202),
                .outputDeviceDisconnected(deviceID: 202),
            ]
        )

        monitor.stop()
        #expect(halBackend.activeCount == 0)
        #expect(halBackend.removedCount == 3)
    }
}

// MARK: - Test Doubles

private final class SessionMonitorEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [AudioSessionMonitorEvent] = []

    var events: [AudioSessionMonitorEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func record(_ event: AudioSessionMonitorEvent) {
        lock.lock()
        storage.append(event)
        lock.unlock()
    }
}

private final class MockSessionQueryState: @unchecked Sendable {
    private let lock = NSLock()
    private var aliveDeviceIDs: Set<AudioDeviceID>
    private var sampleRates: [AudioDeviceID: Double]
    private var alivePIDs: Set<pid_t>
    private var halProcessPIDs: [AudioObjectID: pid_t]

    init(
        aliveDeviceIDs: Set<AudioDeviceID>,
        sampleRates: [AudioDeviceID: Double],
        alivePIDs: Set<pid_t> = [],
        halProcessPIDs: [AudioObjectID: pid_t] = [:]
    ) {
        self.aliveDeviceIDs = aliveDeviceIDs
        self.sampleRates = sampleRates
        self.alivePIDs = alivePIDs
        self.halProcessPIDs = halProcessPIDs
    }

    var query: CoreAudioSessionMonitorQuery {
        CoreAudioSessionMonitorQuery(
            nominalSampleRate: { [weak self] id in
                self?.sampleRate(for: id)
            },
            isDeviceAlive: { [weak self] id in
                self?.isDeviceAlive(id) ?? false
            },
            processPID: { [weak self] id in
                self?.processPID(for: id)
            },
            isProcessAlive: { [weak self] pid in
                self?.isProcessAlive(pid) ?? false
            }
        )
    }

    func setSampleRate(_ rate: Double?, for id: AudioDeviceID) {
        lock.lock()
        sampleRates[id] = rate
        lock.unlock()
    }

    func markDeviceDead(_ id: AudioDeviceID) {
        lock.lock()
        aliveDeviceIDs.remove(id)
        lock.unlock()
    }

    func markProcessDead(_ pid: pid_t) {
        lock.lock()
        alivePIDs.remove(pid)
        lock.unlock()
    }

    func removeHALProcess(_ id: AudioObjectID) {
        lock.lock()
        halProcessPIDs.removeValue(forKey: id)
        lock.unlock()
    }

    private func sampleRate(for id: AudioDeviceID) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        return sampleRates[id]
    }

    private func isDeviceAlive(_ id: AudioDeviceID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return aliveDeviceIDs.contains(id)
    }

    private func processPID(for id: AudioObjectID) -> pid_t? {
        lock.lock()
        defer { lock.unlock() }
        return halProcessPIDs[id]
    }

    private func isProcessAlive(_ pid: pid_t) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return alivePIDs.contains(pid)
    }
}

private final class MockProcessExitMonitor: ProcessExitMonitoring, @unchecked Sendable {
    let pid: pid_t
    private let onExit: @Sendable () -> Void
    private let lock = NSLock()
    private var _cancelCount = 0

    init(pid: pid_t, onExit: @escaping @Sendable () -> Void) {
        self.pid = pid
        self.onExit = onExit
    }

    var cancelCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _cancelCount
    }

    func cancel() {
        lock.lock()
        _cancelCount += 1
        lock.unlock()
    }

    func triggerExit() {
        onExit()
    }
}

private final class MockProcessExitMonitorFactory: ProcessExitMonitorFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [MockProcessExitMonitor] = []

    var createdMonitors: [MockProcessExitMonitor] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func startMonitoring(
        pid: pid_t,
        queue: DispatchQueue,
        onExit: @escaping @Sendable () -> Void
    ) -> any ProcessExitMonitoring {
        let monitor = MockProcessExitMonitor(pid: pid, onExit: onExit)
        lock.lock()
        storage.append(monitor)
        lock.unlock()
        return monitor
    }
}

internal final class MockLiveCaptureHALListenerBackend: HALPropertyListenerBackend, @unchecked Sendable {
    private struct Entry {
        let token: HALPropertyListenerToken
        let objectID: AudioObjectID
        let selector: AudioObjectPropertySelector
        let scope: AudioObjectPropertyScope
        let handler: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var _addedCount = 0
    private var _removedCount = 0
    var shouldFailAdd = false
    var onAddListener: (@Sendable (Int) -> Void)?

    var activeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    var removedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _removedCount
    }

    func addListener(
        objectID: AudioObjectID,
        address: AudioObjectPropertyAddress,
        queue: DispatchQueue,
        handler: @escaping @Sendable () -> Void
    ) -> HALPropertyListenerToken? {
        lock.lock()
        if shouldFailAdd {
            lock.unlock()
            return nil
        }
        _addedCount += 1
        let currentCount = _addedCount
        let callback = onAddListener
        let token = HALPropertyListenerToken(
            id: UUID(),
            objectID: objectID,
            address: address,
            queue: queue,
            block: nil
        )
        entries.append(
            Entry(
                token: token,
                objectID: objectID,
                selector: address.mSelector,
                scope: address.mScope,
                handler: handler
            )
        )
        lock.unlock()
        callback?(currentCount)
        return token
    }

    func removeListener(_ token: HALPropertyListenerToken) {
        lock.lock()
        if let index = entries.firstIndex(where: { $0.token.id == token.id }) {
            entries.remove(at: index)
            _removedCount += 1
        }
        lock.unlock()
    }

    func hasListener(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries.contains {
            $0.objectID == objectID && $0.selector == selector && $0.scope == scope
        }
    }

    func handler(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope? = nil
    ) -> (@Sendable () -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        return entries.first {
            $0.objectID == objectID
                && $0.selector == selector
                && (scope == nil || $0.scope == scope)
        }?.handler
    }

    func fire(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope? = nil
    ) {
        lock.lock()
        let matching = entries.filter {
            $0.objectID == objectID
                && $0.selector == selector
                && (scope == nil || $0.scope == scope)
        }
        lock.unlock()
        for entry in matching {
            entry.handler()
        }
    }
}
