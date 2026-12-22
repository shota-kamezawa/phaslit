import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import Testing

@testable import PhaslitInputMonitor

@Suite("InputMonitorSessionMonitor Tests")
struct InputMonitorSessionMonitorTests {
    @Test("Registers all HAL listeners and device observer for distinct devices and dispatches all events")
    func distinctDevicesRegistersAndDispatchesAllEvents() {
        let inputDevice = AudioInputDevice(
            id: 101,
            uid: "USB-Guitar-Interface",
            name: "USB Guitar Interface",
            inputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .usb
        )
        let outputDevice = AudioOutputDevice(
            id: 202,
            uid: "BuiltInSpeakers",
            name: "MacBook Speakers",
            sampleRate: 48_000
        )

        let halBackend = MockMonitorHALListenerBackend()
        let observerFactory = MockDeviceObserverFactory()
        let deviceState = MockHALDeviceState(
            aliveIDs: [101, 202],
            allDeviceIDs: [101, 202],
            sampleRates: [101: 48_000, 202: 48_000]
        )
        let recorder = MonitorEventRecorder()

        let factory = CoreAudioInputMonitorSessionMonitorFactory(
            inputDeviceObserverFactory: observerFactory,
            listenerBackend: halBackend,
            deviceQuery: deviceState.query
        )
        let monitor = factory.startMonitoring(inputDevice: inputDevice, outputDevice: outputDevice) { event in
            recorder.record(event)
        }

        // Expect 7 distinct HAL property listeners:
        // system: defaultOutput
        // input (101): isAlive, nominalSampleRate, streamConfiguration(input)
        // output (202): isAlive, nominalSampleRate, streamConfiguration(output)
        #expect(halBackend.activeCount == 7)
        #expect(
            halBackend.hasListener(
                objectID: AudioObjectID(kAudioObjectSystemObject),
                selector: kAudioHardwarePropertyDefaultOutputDevice,
                scope: kAudioObjectPropertyScopeGlobal
            )
        )
        #expect(
            halBackend.hasListener(
                objectID: 101,
                selector: kAudioDevicePropertyDeviceIsAlive,
                scope: kAudioObjectPropertyScopeGlobal
            )
        )
        #expect(
            halBackend.hasListener(
                objectID: 101,
                selector: kAudioDevicePropertyNominalSampleRate,
                scope: kAudioObjectPropertyScopeGlobal
            )
        )
        #expect(
            halBackend.hasListener(
                objectID: 101,
                selector: kAudioDevicePropertyStreamConfiguration,
                scope: kAudioDevicePropertyScopeInput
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
                selector: kAudioDevicePropertyNominalSampleRate,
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
        #expect(observerFactory.observers.count == 1)
        #expect(observerFactory.observers[0].startCount == 1)
        #expect(observerFactory.observers[0].stopCount == 0)

        // Fire liveness notifications while devices are still alive -> no disconnect event emitted.
        halBackend.fire(objectID: 101, selector: kAudioDevicePropertyDeviceIsAlive)
        halBackend.fire(objectID: 202, selector: kAudioDevicePropertyDeviceIsAlive)
        #expect(recorder.events.isEmpty)

        // Fire default output, sample-rate, and stream configuration changes.
        halBackend.fire(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice
        )
        deviceState.setSampleRate(96_000, for: 101)
        halBackend.fire(objectID: 101, selector: kAudioDevicePropertyNominalSampleRate)
        deviceState.setSampleRate(44_100, for: 202)
        halBackend.fire(objectID: 202, selector: kAudioDevicePropertyNominalSampleRate)
        halBackend.fire(
            objectID: 101,
            selector: kAudioDevicePropertyStreamConfiguration,
            scope: kAudioDevicePropertyScopeInput
        )
        halBackend.fire(
            objectID: 202,
            selector: kAudioDevicePropertyStreamConfiguration,
            scope: kAudioDevicePropertyScopeOutput
        )

        // Output device unplug emits outputDeviceDisconnected once.
        deviceState.markDead(202)
        halBackend.fire(objectID: 202, selector: kAudioDevicePropertyDeviceIsAlive)
        halBackend.fire(objectID: 202, selector: kAudioDevicePropertyDeviceIsAlive)

        // Input device unplug emits inputDeviceDisconnected once and suppresses subsequent events.
        deviceState.markDead(101)
        halBackend.fire(objectID: 101, selector: kAudioDevicePropertyDeviceIsAlive)
        halBackend.fire(objectID: 101, selector: kAudioDevicePropertyDeviceIsAlive)
        halBackend.fire(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice
        )

        #expect(
            recorder.events == [
                .defaultOutputDeviceChanged,
                .inputDeviceSampleRateChanged(deviceID: 101, sampleRate: 96_000),
                .outputDeviceSampleRateChanged(deviceID: 202, sampleRate: 44_100),
                .inputDeviceConfigurationChanged(deviceID: 101),
                .outputDeviceConfigurationChanged(deviceID: 202),
                .outputDeviceDisconnected(deviceID: 202),
                .inputDeviceDisconnected(inputDevice),
            ]
        )

        // Stopping removes every registered listener and stops the device list observer idempotently.
        monitor.stop()
        monitor.stop()
        #expect(halBackend.activeCount == 0)
        #expect(halBackend.removedCount == 7)
        #expect(observerFactory.observers[0].stopCount == 1)
    }

    @Test("Deduplicates shared full-duplex device listeners and prioritizes input disconnection on unplug")
    func sharedFullDuplexDeviceDeduplicatesAndPrioritizesInputDisconnect() {
        let sharedInput = AudioInputDevice(
            id: 300,
            uid: "Scarlett-2i2",
            name: "Scarlett 2i2",
            inputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .usb
        )
        let sharedOutput = AudioOutputDevice(
            id: 300,
            uid: "Scarlett-2i2",
            name: "Scarlett 2i2",
            sampleRate: 48_000
        )

        let halBackend = MockMonitorHALListenerBackend()
        let observerFactory = MockDeviceObserverFactory()
        let deviceState = MockHALDeviceState(
            aliveIDs: [300],
            allDeviceIDs: [300],
            sampleRates: [300: 48_000]
        )
        let recorder = MonitorEventRecorder()

        let monitor = CoreAudioInputMonitorSessionMonitor(
            inputDevice: sharedInput,
            outputDevice: sharedOutput,
            inputDeviceObserverFactory: observerFactory,
            listenerBackend: halBackend,
            deviceQuery: deviceState.query
        ) { event in
            recorder.record(event)
        }
        monitor.start()
        monitor.start()  // Idempotent.

        // Expect 5 listeners: system defaultOutput + shared isAlive + shared sampleRate
        // + input streamConfig(Input) + output streamConfig(Output).
        #expect(halBackend.activeCount == 5)

        // Both input and output stream configuration scopes are independently observed.
        halBackend.fire(
            objectID: 300,
            selector: kAudioDevicePropertyStreamConfiguration,
            scope: kAudioDevicePropertyScopeInput
        )
        halBackend.fire(
            objectID: 300,
            selector: kAudioDevicePropertyStreamConfiguration,
            scope: kAudioDevicePropertyScopeOutput
        )

        // Unplugging the shared device emits inputDeviceDisconnected (never outputDeviceDisconnected).
        deviceState.markDead(300)
        deviceState.removeFromDeviceList(300)
        halBackend.fire(objectID: 300, selector: kAudioDevicePropertyDeviceIsAlive)
        observerFactory.observers[0].emit(.deviceListChanged)

        #expect(
            recorder.events == [
                .inputDeviceConfigurationChanged(deviceID: 300),
                .outputDeviceConfigurationChanged(deviceID: 300),
                .inputDeviceDisconnected(sharedInput),
            ]
        )

        monitor.stop()
        #expect(halBackend.activeCount == 0)
        #expect(observerFactory.observers[0].stopCount == 1)
    }

    @Test("Detects input/output removal via HAL device list observer and ignores unrelated device churn")
    func deviceListObserverFallbackAndUnrelatedChurnFiltering() {
        let inputDevice = AudioInputDevice(
            id: 10,
            uid: "USB-Input",
            name: "USB Input",
            inputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .usb
        )
        let outputDevice = AudioOutputDevice(
            id: 20,
            uid: "USB-DAC",
            name: "USB DAC",
            sampleRate: 48_000
        )

        let halBackend = MockMonitorHALListenerBackend()
        let observerFactory = MockDeviceObserverFactory()
        let deviceState = MockHALDeviceState(
            aliveIDs: [10, 20],
            allDeviceIDs: [10, 20, 999],
            sampleRates: [10: 48_000, 20: 48_000]
        )
        let recorder = MonitorEventRecorder()

        let monitor = CoreAudioInputMonitorSessionMonitor(
            inputDevice: inputDevice,
            outputDevice: outputDevice,
            inputDeviceObserverFactory: observerFactory,
            listenerBackend: halBackend,
            deviceQuery: deviceState.query
        ) { event in
            recorder.record(event)
        }
        monitor.start()

        let observer = observerFactory.observers[0]

        // Default input device switch and unrelated device churn (e.g. temporary aggregate device)
        // must not trigger spurious disconnection events.
        observer.emit(.defaultInputDeviceChanged)
        deviceState.removeFromDeviceList(999)
        observer.emit(.deviceListChanged)
        #expect(recorder.events.isEmpty)

        // Output disappears from HAL device list even before isDeviceAlive flips -> outputDeviceDisconnected once.
        deviceState.removeFromDeviceList(20)
        observer.emit(.deviceListChanged)
        observer.emit(.deviceListChanged)
        #expect(recorder.events == [.outputDeviceDisconnected(deviceID: 20)])

        // Input disappears from HAL device list -> inputDeviceDisconnected once.
        deviceState.removeFromDeviceList(10)
        observer.emit(.deviceListChanged)
        observer.emit(.deviceListChanged)
        #expect(
            recorder.events == [
                .outputDeviceDisconnected(deviceID: 20),
                .inputDeviceDisconnected(inputDevice),
            ]
        )

        monitor.stop()
    }

    @Test("Emits disconnection asynchronously when a device is already dead at monitor startup")
    func detectsAlreadyDisconnectedDeviceAtStartup() {
        let inputDevice = AudioInputDevice(
            id: 41,
            uid: "Unplugged-Mic",
            name: "Unplugged Mic",
            inputChannelCount: 1,
            sampleRate: 48_000,
            transportType: .usb
        )
        let outputDevice = AudioOutputDevice(
            id: 42,
            uid: "Speakers",
            name: "Speakers",
            sampleRate: 48_000
        )

        // Case 1: Input already dead on start.
        do {
            let halBackend = MockMonitorHALListenerBackend()
            let observerFactory = MockDeviceObserverFactory()
            let deviceState = MockHALDeviceState(aliveIDs: [42], allDeviceIDs: [42], sampleRates: [:])
            let semaphore = DispatchSemaphore(value: 0)
            let recorder = MonitorEventRecorder()

            let monitor = CoreAudioInputMonitorSessionMonitor(
                inputDevice: inputDevice,
                outputDevice: outputDevice,
                inputDeviceObserverFactory: observerFactory,
                listenerBackend: halBackend,
                deviceQuery: deviceState.query
            ) { event in
                recorder.record(event)
                semaphore.signal()
            }
            monitor.start()

            #expect(semaphore.wait(timeout: .now() + 2.0) == .success)
            #expect(recorder.events == [.inputDeviceDisconnected(inputDevice)])
            monitor.stop()
        }

        // Case 2: Output already dead on start while input is alive.
        do {
            let halBackend = MockMonitorHALListenerBackend()
            let observerFactory = MockDeviceObserverFactory()
            let deviceState = MockHALDeviceState(aliveIDs: [41], allDeviceIDs: [41], sampleRates: [:])
            let semaphore = DispatchSemaphore(value: 0)
            let recorder = MonitorEventRecorder()

            let monitor = CoreAudioInputMonitorSessionMonitor(
                inputDevice: inputDevice,
                outputDevice: outputDevice,
                inputDeviceObserverFactory: observerFactory,
                listenerBackend: halBackend,
                deviceQuery: deviceState.query
            ) { event in
                recorder.record(event)
                semaphore.signal()
            }
            monitor.start()

            #expect(semaphore.wait(timeout: .now() + 2.0) == .success)
            #expect(recorder.events == [.outputDeviceDisconnected(deviceID: 42)])
            monitor.stop()
        }
    }

    @Test("Cleans up all listeners and observer automatically on deinit and tolerates partial registration failure")
    func deinitCleanupPartialRegistrationAndNoOpFactory() {
        let inputDevice = AudioInputDevice(
            id: 51,
            uid: "Input-51",
            name: "Input 51",
            inputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .usb
        )
        let outputDevice = AudioOutputDevice(
            id: 52,
            uid: "Output-52",
            name: "Output 52",
            sampleRate: 48_000
        )

        let halBackend = MockMonitorHALListenerBackend(
            failingSelectors: [kAudioDevicePropertyNominalSampleRate]
        )
        let observerFactory = MockDeviceObserverFactory()
        let deviceState = MockHALDeviceState(aliveIDs: [51, 52], allDeviceIDs: [51, 52], sampleRates: [:])
        let recorder = MonitorEventRecorder()

        do {
            let monitor = CoreAudioInputMonitorSessionMonitor(
                inputDevice: inputDevice,
                outputDevice: outputDevice,
                inputDeviceObserverFactory: observerFactory,
                listenerBackend: halBackend,
                deviceQuery: deviceState.query
            ) { event in
                recorder.record(event)
            }
            monitor.start()
            // 7 total minus 2 nominalSampleRate listeners that failed to register.
            #expect(halBackend.activeCount == 5)
            #expect(observerFactory.observers[0].stopCount == 0)
        }

        // Deallocation automatically unregisters all 5 active listeners and stops the observer.
        #expect(halBackend.activeCount == 0)
        #expect(halBackend.removedCount == 5)
        #expect(observerFactory.observers[0].stopCount == 1)

        // Firing after deinit / stop emits nothing.
        halBackend.fire(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice
        )
        #expect(recorder.events.isEmpty)

        // No-op factory returns an inert, idempotent handle.
        let noOpFactory = NoOpInputMonitorSessionMonitorFactory()
        let noOpHandle = noOpFactory.startMonitoring(inputDevice: inputDevice, outputDevice: outputDevice) { _ in }
        noOpHandle.stop()
        noOpHandle.stop()
        let noOpPinnedHandle = noOpFactory.startMonitoring(
            inputDevice: inputDevice,
            outputDevice: outputDevice,
            followDefaultOutputDevice: false
        ) { _ in }
        noOpPinnedHandle.stop()
    }

    @Test("Skips default output listener when followDefaultOutputDevice is false while still observing active devices")
    func skipsDefaultOutputListenerWhenPinnedToExplicitDevice() {
        let inputDevice = AudioInputDevice(
            id: 101,
            uid: "USB-Guitar-Interface",
            name: "USB Guitar Interface",
            inputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .usb
        )
        let outputDevice = AudioOutputDevice(
            id: 202,
            uid: "USB-DAC",
            name: "USB DAC",
            sampleRate: 48_000
        )

        let halBackend = MockMonitorHALListenerBackend()
        let observerFactory = MockDeviceObserverFactory()
        let deviceState = MockHALDeviceState(
            aliveIDs: [101, 202],
            allDeviceIDs: [101, 202],
            sampleRates: [101: 48_000, 202: 48_000]
        )
        let recorder = MonitorEventRecorder()

        let factory = CoreAudioInputMonitorSessionMonitorFactory(
            inputDeviceObserverFactory: observerFactory,
            listenerBackend: halBackend,
            deviceQuery: deviceState.query
        )
        let monitor = factory.startMonitoring(
            inputDevice: inputDevice,
            outputDevice: outputDevice,
            followDefaultOutputDevice: false
        ) { event in
            recorder.record(event)
        }

        // 6 listeners (7 minus kAudioHardwarePropertyDefaultOutputDevice).
        #expect(halBackend.activeCount == 6)
        #expect(
            !halBackend.hasListener(
                objectID: AudioObjectID(kAudioObjectSystemObject),
                selector: kAudioHardwarePropertyDefaultOutputDevice,
                scope: kAudioObjectPropertyScopeGlobal
            )
        )

        // Default output change is not observed.
        halBackend.fire(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice
        )
        #expect(recorder.events.isEmpty)

        // Active device sample-rate, stream configuration, and disconnect events are still observed.
        deviceState.setSampleRate(96_000, for: 101)
        halBackend.fire(objectID: 101, selector: kAudioDevicePropertyNominalSampleRate)
        deviceState.setSampleRate(44_100, for: 202)
        halBackend.fire(objectID: 202, selector: kAudioDevicePropertyNominalSampleRate)
        halBackend.fire(
            objectID: 101,
            selector: kAudioDevicePropertyStreamConfiguration,
            scope: kAudioDevicePropertyScopeInput
        )
        halBackend.fire(
            objectID: 202,
            selector: kAudioDevicePropertyStreamConfiguration,
            scope: kAudioDevicePropertyScopeOutput
        )
        deviceState.markDead(202)
        halBackend.fire(objectID: 202, selector: kAudioDevicePropertyDeviceIsAlive)

        #expect(
            recorder.events == [
                .inputDeviceSampleRateChanged(deviceID: 101, sampleRate: 96_000),
                .outputDeviceSampleRateChanged(deviceID: 202, sampleRate: 44_100),
                .inputDeviceConfigurationChanged(deviceID: 101),
                .outputDeviceConfigurationChanged(deviceID: 202),
                .outputDeviceDisconnected(deviceID: 202),
            ]
        )

        monitor.stop()
        #expect(halBackend.activeCount == 0)
        #expect(halBackend.removedCount == 6)
    }
}

// MARK: - Mocks

private final class MonitorEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [InputMonitorSessionMonitorEvent] = []

    func record(_ event: InputMonitorSessionMonitorEvent) {
        lock.lock()
        storage.append(event)
        lock.unlock()
    }

    var events: [InputMonitorSessionMonitorEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

private final class MockHALDeviceState: @unchecked Sendable {
    private let lock = NSLock()
    private var aliveIDs: Set<AudioDeviceID>
    private var deviceList: [AudioDeviceID]
    private var sampleRates: [AudioDeviceID: Double]

    init(
        aliveIDs: Set<AudioDeviceID>,
        allDeviceIDs: [AudioDeviceID],
        sampleRates: [AudioDeviceID: Double]
    ) {
        self.aliveIDs = aliveIDs
        self.deviceList = allDeviceIDs
        self.sampleRates = sampleRates
    }

    var query: CoreAudioMonitorDeviceQuery {
        CoreAudioMonitorDeviceQuery(
            isDeviceAlive: { [self] id in
                lock.lock()
                defer { lock.unlock() }
                return aliveIDs.contains(id)
            },
            nominalSampleRate: { [self] id in
                lock.lock()
                defer { lock.unlock() }
                return sampleRates[id]
            },
            allDeviceIDs: { [self] in
                lock.lock()
                defer { lock.unlock() }
                return deviceList
            }
        )
    }

    func markDead(_ id: AudioDeviceID) {
        lock.lock()
        aliveIDs.remove(id)
        lock.unlock()
    }

    func removeFromDeviceList(_ id: AudioDeviceID) {
        lock.lock()
        deviceList.removeAll { $0 == id }
        lock.unlock()
    }

    func setSampleRate(_ rate: Double, for id: AudioDeviceID) {
        lock.lock()
        sampleRates[id] = rate
        lock.unlock()
    }
}

private final class MockMonitorHALListenerBackend: HALPropertyListenerBackend, @unchecked Sendable {
    private struct Entry {
        let token: HALPropertyListenerToken
        let handler: @Sendable () -> Void
    }

    private let lock = NSLock()
    private let failingSelectors: Set<AudioObjectPropertySelector>
    private var activeEntries: [UUID: Entry] = [:]
    private var _removedCount = 0

    init(failingSelectors: Set<AudioObjectPropertySelector> = []) {
        self.failingSelectors = failingSelectors
    }

    var activeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return activeEntries.count
    }

    var removedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _removedCount
    }

    func hasListener(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeEntries.values.contains { entry in
            entry.token.objectID == objectID
                && entry.token.address.mSelector == selector
                && entry.token.address.mScope == scope
        }
    }

    func addListener(
        objectID: AudioObjectID,
        address: AudioObjectPropertyAddress,
        queue: DispatchQueue,
        handler: @escaping @Sendable () -> Void
    ) -> HALPropertyListenerToken? {
        lock.lock()
        defer { lock.unlock() }
        guard !failingSelectors.contains(address.mSelector) else {
            return nil
        }
        let token = HALPropertyListenerToken(
            id: UUID(),
            objectID: objectID,
            address: address,
            queue: queue,
            block: nil
        )
        activeEntries[token.id] = Entry(token: token, handler: handler)
        return token
    }

    func removeListener(_ token: HALPropertyListenerToken) {
        lock.lock()
        defer { lock.unlock() }
        _removedCount += 1
        activeEntries.removeValue(forKey: token.id)
    }

    func fire(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope? = nil
    ) {
        lock.lock()
        let handlers = activeEntries.values
            .filter { entry in
                entry.token.objectID == objectID
                    && entry.token.address.mSelector == selector
                    && (scope == nil || entry.token.address.mScope == scope)
            }
            .map(\.handler)
        lock.unlock()

        for handler in handlers {
            handler()
        }
    }
}

private final class MockDeviceObserver: AudioInputDeviceObserving, @unchecked Sendable {
    private let onEvent: @Sendable (AudioInputDeviceChangeEvent) -> Void
    private let lock = NSLock()
    private var _startCount = 0
    private var _stopCount = 0

    var startCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _startCount
    }

    var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _stopCount
    }

    init(onEvent: @escaping @Sendable (AudioInputDeviceChangeEvent) -> Void) {
        self.onEvent = onEvent
    }

    func start() {
        lock.lock()
        _startCount += 1
        lock.unlock()
    }

    func stop() {
        lock.lock()
        _stopCount += 1
        lock.unlock()
    }

    func emit(_ event: AudioInputDeviceChangeEvent) {
        onEvent(event)
    }
}

private final class MockDeviceObserverFactory: AudioInputDeviceObserverFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var _observers: [MockDeviceObserver] = []

    var observers: [MockDeviceObserver] {
        lock.lock()
        defer { lock.unlock() }
        return _observers
    }

    func makeObserver(
        onEvent: @escaping @Sendable (AudioInputDeviceChangeEvent) -> Void
    ) -> any AudioInputDeviceObserving {
        let observer = MockDeviceObserver(onEvent: onEvent)
        lock.lock()
        _observers.append(observer)
        lock.unlock()
        return observer
    }
}
