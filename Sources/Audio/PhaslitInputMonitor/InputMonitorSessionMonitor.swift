import CoreAudio
import Foundation
import PhaslitCoreAudioHAL

/// Low-level hardware environment events observed during an active hardware input monitoring session.
package enum InputMonitorSessionMonitorEvent: Equatable, Sendable {
    /// The active input hardware device was unplugged, deactivated, or removed from the HAL.
    case inputDeviceDisconnected(AudioInputDevice)
    /// The nominal sample rate of the active input hardware device changed.
    case inputDeviceSampleRateChanged(deviceID: AudioDeviceID, sampleRate: Double)
    /// The input stream configuration (e.g., channel layout) of the active input device changed.
    case inputDeviceConfigurationChanged(deviceID: AudioDeviceID)
    /// The system default audio output device changed.
    case defaultOutputDeviceChanged
    /// The active output hardware device was unplugged, deactivated, or removed from the HAL.
    case outputDeviceDisconnected(deviceID: AudioDeviceID)
    /// The nominal sample rate of the active output hardware device changed.
    case outputDeviceSampleRateChanged(deviceID: AudioDeviceID, sampleRate: Double)
    /// The output stream configuration (e.g., channel layout) of the active output device changed.
    case outputDeviceConfigurationChanged(deviceID: AudioDeviceID)
}

/// Active handle returned by `InputMonitorSessionMonitorFactory`.
package protocol InputMonitorSessionMonitoring: AnyObject, Sendable {
    /// Stops all HAL property listeners and device observers. Must be idempotent.
    func stop()
}

/// Factory that creates an environment monitor for a running `InputMonitorAudioEngine` session.
package protocol InputMonitorSessionMonitorFactory: Sendable {
    func startMonitoring(
        inputDevice: AudioInputDevice,
        outputDevice: AudioOutputDevice,
        onEvent: @escaping @Sendable (InputMonitorSessionMonitorEvent) -> Void
    ) -> any InputMonitorSessionMonitoring

    func startMonitoring(
        inputDevice: AudioInputDevice,
        outputDevice: AudioOutputDevice,
        followDefaultOutputDevice: Bool,
        onEvent: @escaping @Sendable (InputMonitorSessionMonitorEvent) -> Void
    ) -> any InputMonitorSessionMonitoring
}

extension InputMonitorSessionMonitorFactory {
    package func startMonitoring(
        inputDevice: AudioInputDevice,
        outputDevice: AudioOutputDevice,
        followDefaultOutputDevice: Bool,
        onEvent: @escaping @Sendable (InputMonitorSessionMonitorEvent) -> Void
    ) -> any InputMonitorSessionMonitoring {
        startMonitoring(
            inputDevice: inputDevice,
            outputDevice: outputDevice,
            onEvent: onEvent
        )
    }
}

/// No-op monitor factory used when testing with custom mock backends that do not attach to live Core Audio HAL.
package final class NoOpInputMonitorSessionMonitorFactory: InputMonitorSessionMonitorFactory {
    package init() {}

    package func startMonitoring(
        inputDevice: AudioInputDevice,
        outputDevice: AudioOutputDevice,
        onEvent: @escaping @Sendable (InputMonitorSessionMonitorEvent) -> Void
    ) -> any InputMonitorSessionMonitoring {
        NoOpInputMonitorSessionMonitor()
    }

    package func startMonitoring(
        inputDevice: AudioInputDevice,
        outputDevice: AudioOutputDevice,
        followDefaultOutputDevice: Bool,
        onEvent: @escaping @Sendable (InputMonitorSessionMonitorEvent) -> Void
    ) -> any InputMonitorSessionMonitoring {
        NoOpInputMonitorSessionMonitor()
    }
}

private final class NoOpInputMonitorSessionMonitor: InputMonitorSessionMonitoring {
    func stop() {}
}

/// Internal injectable wrapper over Core Audio HAL device status queries for deterministic unit testing.
internal struct CoreAudioMonitorDeviceQuery: Sendable {
    let isDeviceAlive: @Sendable (AudioDeviceID) -> Bool
    let nominalSampleRate: @Sendable (AudioDeviceID) -> Double?
    let allDeviceIDs: @Sendable () -> [AudioDeviceID]?

    static let live = CoreAudioMonitorDeviceQuery(
        isDeviceAlive: { CoreAudioHAL.isDeviceAlive($0) },
        nominalSampleRate: { CoreAudioHAL.nominalSampleRate(for: $0) },
        allDeviceIDs: { try? CoreAudioHAL.allDeviceIDs() }
    )
}

/// Live Core Audio HAL monitor factory for production hardware input monitoring sessions.
package final class CoreAudioInputMonitorSessionMonitorFactory: InputMonitorSessionMonitorFactory {
    private let inputDeviceObserverFactory: any AudioInputDeviceObserverFactory
    private let listenerBackend: any HALPropertyListenerBackend
    private let deviceQuery: CoreAudioMonitorDeviceQuery

    package init(
        inputDeviceObserverFactory: any AudioInputDeviceObserverFactory = CoreAudioInputDeviceObserverFactory()
    ) {
        self.inputDeviceObserverFactory = inputDeviceObserverFactory
        self.listenerBackend = LiveHALPropertyListenerBackend()
        self.deviceQuery = .live
    }

    internal init(
        inputDeviceObserverFactory: any AudioInputDeviceObserverFactory,
        listenerBackend: any HALPropertyListenerBackend,
        deviceQuery: CoreAudioMonitorDeviceQuery
    ) {
        self.inputDeviceObserverFactory = inputDeviceObserverFactory
        self.listenerBackend = listenerBackend
        self.deviceQuery = deviceQuery
    }

    package func startMonitoring(
        inputDevice: AudioInputDevice,
        outputDevice: AudioOutputDevice,
        onEvent: @escaping @Sendable (InputMonitorSessionMonitorEvent) -> Void
    ) -> any InputMonitorSessionMonitoring {
        startMonitoring(
            inputDevice: inputDevice,
            outputDevice: outputDevice,
            followDefaultOutputDevice: true,
            onEvent: onEvent
        )
    }

    package func startMonitoring(
        inputDevice: AudioInputDevice,
        outputDevice: AudioOutputDevice,
        followDefaultOutputDevice: Bool,
        onEvent: @escaping @Sendable (InputMonitorSessionMonitorEvent) -> Void
    ) -> any InputMonitorSessionMonitoring {
        let monitor = CoreAudioInputMonitorSessionMonitor(
            inputDevice: inputDevice,
            outputDevice: outputDevice,
            followDefaultOutputDevice: followDefaultOutputDevice,
            inputDeviceObserverFactory: inputDeviceObserverFactory,
            listenerBackend: listenerBackend,
            deviceQuery: deviceQuery,
            onEvent: onEvent
        )
        monitor.start()
        return monitor
    }
}

/// Observes Core Audio HAL device lifecycle, default output changes, sample-rate changes,
/// and stream configuration changes for a single active input monitoring session.
internal final class CoreAudioInputMonitorSessionMonitor: InputMonitorSessionMonitoring, @unchecked Sendable {
    private let inputDevice: AudioInputDevice
    private let outputDevice: AudioOutputDevice
    private let followDefaultOutputDevice: Bool
    private let isSharedFullDuplexDevice: Bool
    private let inputDeviceObserverFactory: any AudioInputDeviceObserverFactory
    private let listenerBackend: any HALPropertyListenerBackend
    private let deviceQuery: CoreAudioMonitorDeviceQuery
    private let onEvent: @Sendable (InputMonitorSessionMonitorEvent) -> Void
    private let queue: DispatchQueue
    private let lock = NSLock()

    private var registeredTokens: [HALPropertyListenerToken] = []
    private var deviceListObserver: (any AudioInputDeviceObserving)?
    private var isStarted = false
    private var isStopped = false
    private var didEmitInputDisconnected = false
    private var didEmitOutputDisconnected = false

    init(
        inputDevice: AudioInputDevice,
        outputDevice: AudioOutputDevice,
        followDefaultOutputDevice: Bool = true,
        inputDeviceObserverFactory: any AudioInputDeviceObserverFactory = CoreAudioInputDeviceObserverFactory(),
        listenerBackend: any HALPropertyListenerBackend = LiveHALPropertyListenerBackend(),
        deviceQuery: CoreAudioMonitorDeviceQuery = .live,
        queue: DispatchQueue = DispatchQueue(
            label: "io.github.shota-kamezawa.phaslit.input-monitor-session-monitor"
        ),
        onEvent: @escaping @Sendable (InputMonitorSessionMonitorEvent) -> Void
    ) {
        self.inputDevice = inputDevice
        self.outputDevice = outputDevice
        self.followDefaultOutputDevice = followDefaultOutputDevice
        self.isSharedFullDuplexDevice = inputDevice.id == outputDevice.id
        self.inputDeviceObserverFactory = inputDeviceObserverFactory
        self.listenerBackend = listenerBackend
        self.deviceQuery = deviceQuery
        self.queue = queue
        self.onEvent = onEvent
    }

    deinit {
        stop()
    }

    func start() {
        lock.lock()
        guard !isStarted, !isStopped else {
            lock.unlock()
            return
        }
        isStarted = true
        lock.unlock()

        var tokens: [HALPropertyListenerToken] = []
        let inputID = inputDevice.id
        let outputID = outputDevice.id

        // 1. System default output device changes (triggers reconfiguration including
        //    single-device <-> Private Aggregate Device topology switching).
        //    Only observed when following the system default output device.
        if followDefaultOutputDevice {
            registerListener(
                objectID: AudioObjectID(kAudioObjectSystemObject),
                selector: kAudioHardwarePropertyDefaultOutputDevice,
                scope: kAudioObjectPropertyScopeGlobal,
                into: &tokens
            ) { [weak self] in
                self?.emit(.defaultOutputDeviceChanged)
            }
        }

        // 2. Active input device liveness (unplug / invalidation -> safe stop).
        registerListener(
            objectID: inputID,
            selector: kAudioDevicePropertyDeviceIsAlive,
            scope: kAudioObjectPropertyScopeGlobal,
            into: &tokens
        ) { [weak self] in
            self?.checkInputDeviceLiveness()
        }

        // 3. Active input device nominal sample rate changes.
        registerListener(
            objectID: inputID,
            selector: kAudioDevicePropertyNominalSampleRate,
            scope: kAudioObjectPropertyScopeGlobal,
            into: &tokens
        ) { [weak self] in
            guard let self else {
                return
            }
            let rate = self.deviceQuery.nominalSampleRate(inputID) ?? 0
            self.emit(.inputDeviceSampleRateChanged(deviceID: inputID, sampleRate: rate))
        }

        // 4. Active input device input-scope stream configuration changes.
        registerListener(
            objectID: inputID,
            selector: kAudioDevicePropertyStreamConfiguration,
            scope: kAudioDevicePropertyScopeInput,
            into: &tokens
        ) { [weak self] in
            self?.emit(.inputDeviceConfigurationChanged(deviceID: inputID))
        }

        // 5. Active output device liveness & sample rate (only when distinct from input device;
        //    for a shared full-duplex device, unplugging is handled as input disconnection first).
        if !isSharedFullDuplexDevice {
            registerListener(
                objectID: outputID,
                selector: kAudioDevicePropertyDeviceIsAlive,
                scope: kAudioObjectPropertyScopeGlobal,
                into: &tokens
            ) { [weak self] in
                self?.checkOutputDeviceLiveness()
            }

            registerListener(
                objectID: outputID,
                selector: kAudioDevicePropertyNominalSampleRate,
                scope: kAudioObjectPropertyScopeGlobal,
                into: &tokens
            ) { [weak self] in
                guard let self else {
                    return
                }
                let rate = self.deviceQuery.nominalSampleRate(outputID) ?? 0
                self.emit(.outputDeviceSampleRateChanged(deviceID: outputID, sampleRate: rate))
            }
        }

        // 6. Active output device output-scope stream configuration changes.
        registerListener(
            objectID: outputID,
            selector: kAudioDevicePropertyStreamConfiguration,
            scope: kAudioDevicePropertyScopeOutput,
            into: &tokens
        ) { [weak self] in
            self?.emit(.outputDeviceConfigurationChanged(deviceID: outputID))
        }

        // 7. HAL device list observer fallback (`kAudioHardwarePropertyDevices`) to catch removals
        //    even if a device disappears before `kAudioDevicePropertyDeviceIsAlive` fires.
        let observer = inputDeviceObserverFactory.makeObserver { [weak self] event in
            if case .deviceListChanged = event {
                self?.handleDeviceListChanged()
            }
        }
        observer.start()

        lock.lock()
        guard !isStopped else {
            lock.unlock()
            observer.stop()
            for token in tokens {
                listenerBackend.removeListener(token)
            }
            return
        }
        registeredTokens = tokens
        deviceListObserver = observer
        lock.unlock()

        // Guard against a race where the device vanished between session startup and monitor attachment.
        let inputMissing = isDeviceMissingOrDead(inputID)
        let outputMissing = !isSharedFullDuplexDevice && isDeviceMissingOrDead(outputID)
        if inputMissing {
            queue.async { [weak self] in
                self?.emitInputDisconnectedOnce()
            }
        } else if outputMissing {
            queue.async { [weak self] in
                self?.emitOutputDisconnectedOnce()
            }
        }
    }

    func stop() {
        lock.lock()
        guard !isStopped else {
            lock.unlock()
            return
        }
        isStopped = true
        let tokens = registeredTokens
        registeredTokens.removeAll()
        let observer = deviceListObserver
        deviceListObserver = nil
        lock.unlock()

        observer?.stop()
        for token in tokens {
            listenerBackend.removeListener(token)
        }
    }

    // MARK: - Private Helpers

    private func registerListener(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope,
        into tokens: inout [HALPropertyListenerToken],
        handler: @escaping @Sendable () -> Void
    ) {
        let address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        if let token = listenerBackend.addListener(
            objectID: objectID,
            address: address,
            queue: queue,
            handler: handler
        ) {
            tokens.append(token)
        }
    }

    private func handleDeviceListChanged() {
        if isDeviceMissingOrDead(inputDevice.id) {
            emitInputDisconnectedOnce()
            return
        }
        if !isSharedFullDuplexDevice, isDeviceMissingOrDead(outputDevice.id) {
            emitOutputDisconnectedOnce()
        }
    }

    private func checkInputDeviceLiveness() {
        if !deviceQuery.isDeviceAlive(inputDevice.id) {
            emitInputDisconnectedOnce()
        }
    }

    private func checkOutputDeviceLiveness() {
        if !deviceQuery.isDeviceAlive(outputDevice.id) {
            emitOutputDisconnectedOnce()
        }
    }

    private func isDeviceMissingOrDead(_ deviceID: AudioDeviceID) -> Bool {
        if !deviceQuery.isDeviceAlive(deviceID) {
            return true
        }
        if let allIDs = deviceQuery.allDeviceIDs(), !allIDs.contains(deviceID) {
            return true
        }
        return false
    }

    private func emit(_ event: InputMonitorSessionMonitorEvent) {
        lock.lock()
        let shouldEmit = !isStopped && !didEmitInputDisconnected
        lock.unlock()
        guard shouldEmit else {
            return
        }
        onEvent(event)
    }

    private func emitInputDisconnectedOnce() {
        lock.lock()
        guard !isStopped, !didEmitInputDisconnected else {
            lock.unlock()
            return
        }
        didEmitInputDisconnected = true
        lock.unlock()
        onEvent(.inputDeviceDisconnected(inputDevice))
    }

    private func emitOutputDisconnectedOnce() {
        lock.lock()
        guard !isStopped, !didEmitInputDisconnected, !didEmitOutputDisconnected else {
            lock.unlock()
            return
        }
        didEmitOutputDisconnected = true
        lock.unlock()
        onEvent(.outputDeviceDisconnected(deviceID: outputDevice.id))
    }
}
