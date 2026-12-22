import CoreAudio
import Darwin
import Foundation
import PhaslitCoreAudioHAL

/// Low-level environment or process events observed during an active capture session.
package enum AudioSessionMonitorEvent: Equatable, Sendable {
    case defaultOutputDeviceChanged
    case outputDeviceSampleRateChanged(deviceID: AudioDeviceID, sampleRate: Double)
    case outputDeviceDisconnected(deviceID: AudioDeviceID)
    case outputDeviceConfigurationChanged(deviceID: AudioDeviceID)
    case targetProcessTerminated(AudioProcess)
}

/// Active handle returned by `AudioSessionMonitorFactory`.
package protocol AudioSessionMonitoring: AnyObject, Sendable {
    /// Stops all property listeners and process watchers. Must be idempotent.
    func stop()
}

/// Factory that creates an environment monitor for a running capture session.
package protocol AudioSessionMonitorFactory: Sendable {
    func startMonitoring(
        source: AudioCaptureSource,
        outputDevice: AudioOutputDevice,
        onEvent: @escaping @Sendable (AudioSessionMonitorEvent) -> Void
    ) -> any AudioSessionMonitoring

    func startMonitoring(
        source: AudioCaptureSource,
        outputDevice: AudioOutputDevice,
        followDefaultOutputDevice: Bool,
        onEvent: @escaping @Sendable (AudioSessionMonitorEvent) -> Void
    ) -> any AudioSessionMonitoring
}

extension AudioSessionMonitorFactory {
    package func startMonitoring(
        source: AudioCaptureSource,
        outputDevice: AudioOutputDevice,
        followDefaultOutputDevice: Bool,
        onEvent: @escaping @Sendable (AudioSessionMonitorEvent) -> Void
    ) -> any AudioSessionMonitoring {
        startMonitoring(source: source, outputDevice: outputDevice, onEvent: onEvent)
    }
}

/// No-op monitor factory used when testing with custom mock backends that do not attach to live Core Audio HAL.
package final class NoOpAudioSessionMonitorFactory: AudioSessionMonitorFactory {
    package init() {}

    package func startMonitoring(
        source: AudioCaptureSource,
        outputDevice: AudioOutputDevice,
        onEvent: @escaping @Sendable (AudioSessionMonitorEvent) -> Void
    ) -> any AudioSessionMonitoring {
        NoOpSessionMonitor()
    }

    package func startMonitoring(
        source: AudioCaptureSource,
        outputDevice: AudioOutputDevice,
        followDefaultOutputDevice: Bool,
        onEvent: @escaping @Sendable (AudioSessionMonitorEvent) -> Void
    ) -> any AudioSessionMonitoring {
        NoOpSessionMonitor()
    }
}

private final class NoOpSessionMonitor: AudioSessionMonitoring {
    func stop() {}
}

/// Internal injectable wrapper over Core Audio HAL and POSIX process liveness queries
/// for deterministic unit testing.
internal struct CoreAudioSessionMonitorQuery: Sendable {
    let nominalSampleRate: @Sendable (AudioDeviceID) -> Double?
    let isDeviceAlive: @Sendable (AudioDeviceID) -> Bool
    let processPID: @Sendable (AudioObjectID) -> pid_t?
    let isProcessAlive: @Sendable (pid_t) -> Bool

    static let live = CoreAudioSessionMonitorQuery(
        nominalSampleRate: { CoreAudioHAL.nominalSampleRate(for: $0) },
        isDeviceAlive: { CoreAudioHAL.isDeviceAlive($0) },
        processPID: { CoreAudioHAL.processPID(for: $0) },
        isProcessAlive: { liveIsProcessAlive($0) }
    )

    static func liveIsProcessAlive(_ pid: pid_t) -> Bool {
        guard pid > 0 else {
            return false
        }
        if kill(pid, 0) == 0 {
            return true
        }
        return errno != ESRCH
    }
}

/// Active handle for an OS process-exit watcher.
internal protocol ProcessExitMonitoring: AnyObject, Sendable {
    func cancel()
}

/// Factory that creates a process-exit watcher on the specified queue.
internal protocol ProcessExitMonitorFactory: Sendable {
    func startMonitoring(
        pid: pid_t,
        queue: DispatchQueue,
        onExit: @escaping @Sendable () -> Void
    ) -> any ProcessExitMonitoring
}

private final class DispatchProcessExitMonitor: ProcessExitMonitoring, @unchecked Sendable {
    private let source: any DispatchSourceProcess

    init(source: any DispatchSourceProcess) {
        self.source = source
    }

    func cancel() {
        source.cancel()
    }
}

private struct DispatchProcessExitMonitorFactory: ProcessExitMonitorFactory {
    func startMonitoring(
        pid: pid_t,
        queue: DispatchQueue,
        onExit: @escaping @Sendable () -> Void
    ) -> any ProcessExitMonitoring {
        let source = DispatchSource.makeProcessSource(
            identifier: pid,
            eventMask: .exit,
            queue: queue
        )
        source.setEventHandler(handler: onExit)
        source.resume()
        return DispatchProcessExitMonitor(source: source)
    }
}

/// Live Core Audio HAL + POSIX kqueue monitor factory for production sessions.
package final class CoreAudioSessionMonitorFactory: AudioSessionMonitorFactory {
    private let listenerBackend: any HALPropertyListenerBackend
    private let query: CoreAudioSessionMonitorQuery
    private let processExitMonitorFactory: any ProcessExitMonitorFactory

    package init() {
        self.listenerBackend = LiveHALPropertyListenerBackend()
        self.query = .live
        self.processExitMonitorFactory = DispatchProcessExitMonitorFactory()
    }

    internal init(
        listenerBackend: any HALPropertyListenerBackend,
        query: CoreAudioSessionMonitorQuery,
        processExitMonitorFactory: any ProcessExitMonitorFactory
    ) {
        self.listenerBackend = listenerBackend
        self.query = query
        self.processExitMonitorFactory = processExitMonitorFactory
    }

    package func startMonitoring(
        source: AudioCaptureSource,
        outputDevice: AudioOutputDevice,
        onEvent: @escaping @Sendable (AudioSessionMonitorEvent) -> Void
    ) -> any AudioSessionMonitoring {
        startMonitoring(
            source: source,
            outputDevice: outputDevice,
            followDefaultOutputDevice: true,
            onEvent: onEvent
        )
    }

    package func startMonitoring(
        source: AudioCaptureSource,
        outputDevice: AudioOutputDevice,
        followDefaultOutputDevice: Bool,
        onEvent: @escaping @Sendable (AudioSessionMonitorEvent) -> Void
    ) -> any AudioSessionMonitoring {
        let monitor = CoreAudioSessionMonitor(
            source: source,
            outputDevice: outputDevice,
            followDefaultOutputDevice: followDefaultOutputDevice,
            listenerBackend: listenerBackend,
            query: query,
            processExitMonitorFactory: processExitMonitorFactory,
            onEvent: onEvent
        )
        monitor.start()
        return monitor
    }
}

/// Observes Core Audio HAL output device properties and target process exit for a single session.
internal final class CoreAudioSessionMonitor: AudioSessionMonitoring, @unchecked Sendable {
    private let source: AudioCaptureSource
    private let outputDevice: AudioOutputDevice
    private let followDefaultOutputDevice: Bool
    private let listenerBackend: any HALPropertyListenerBackend
    private let query: CoreAudioSessionMonitorQuery
    private let processExitMonitorFactory: any ProcessExitMonitorFactory
    private let onEvent: @Sendable (AudioSessionMonitorEvent) -> Void
    private let queue: DispatchQueue
    private let lock = NSLock()

    private var registeredTokens: [HALPropertyListenerToken] = []
    private var processExitMonitor: (any ProcessExitMonitoring)?
    private var isStarted = false
    private var isStopped = false
    private var didEmitProcessTermination = false

    init(
        source: AudioCaptureSource,
        outputDevice: AudioOutputDevice,
        followDefaultOutputDevice: Bool = true,
        listenerBackend: any HALPropertyListenerBackend = LiveHALPropertyListenerBackend(),
        query: CoreAudioSessionMonitorQuery = .live,
        processExitMonitorFactory: any ProcessExitMonitorFactory = DispatchProcessExitMonitorFactory(),
        queue: DispatchQueue = DispatchQueue(label: "io.github.shota-kamezawa.phaslit.session-monitor"),
        onEvent: @escaping @Sendable (AudioSessionMonitorEvent) -> Void
    ) {
        self.source = source
        self.outputDevice = outputDevice
        self.followDefaultOutputDevice = followDefaultOutputDevice
        self.listenerBackend = listenerBackend
        self.query = query
        self.processExitMonitorFactory = processExitMonitorFactory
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

        // 1. Default output device switches (e.g., Built-in Speakers <-> Headphones / USB DAC).
        // Only observed when following the system default output device.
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

        // 2. Sample rate changes on the active output hardware device.
        let deviceID = outputDevice.id
        registerListener(
            objectID: deviceID,
            selector: kAudioDevicePropertyNominalSampleRate,
            scope: kAudioObjectPropertyScopeGlobal,
            into: &tokens
        ) { [weak self] in
            guard let self else {
                return
            }
            let rate = self.query.nominalSampleRate(deviceID) ?? 0
            self.emit(.outputDeviceSampleRateChanged(deviceID: deviceID, sampleRate: rate))
        }

        // 3. Disconnection / invalidation of the active output hardware device.
        registerListener(
            objectID: deviceID,
            selector: kAudioDevicePropertyDeviceIsAlive,
            scope: kAudioObjectPropertyScopeGlobal,
            into: &tokens
        ) { [weak self] in
            guard let self else {
                return
            }
            if !self.query.isDeviceAlive(deviceID) {
                self.emit(.outputDeviceDisconnected(deviceID: deviceID))
            }
        }

        // 4. Stream layout changes on the active output device (e.g., mono <-> stereo).
        registerListener(
            objectID: deviceID,
            selector: kAudioDevicePropertyStreamConfiguration,
            scope: kAudioDevicePropertyScopeOutput,
            into: &tokens
        ) { [weak self] in
            self?.emit(.outputDeviceConfigurationChanged(deviceID: deviceID))
        }

        // 5. Target application termination detection when tapping a specific process.
        var createdExitMonitor: (any ProcessExitMonitoring)?
        var processAlreadyGone: AudioProcess?
        if case .process(let process) = source {
            createdExitMonitor = processExitMonitorFactory.startMonitoring(
                pid: process.pid,
                queue: queue
            ) { [weak self] in
                self?.emitProcessTerminationOnce(process)
            }

            // Fallback HAL process list check in case the process object vanishes from Core Audio.
            registerListener(
                objectID: AudioObjectID(kAudioObjectSystemObject),
                selector: kAudioHardwarePropertyProcessObjectList,
                scope: kAudioObjectPropertyScopeGlobal,
                into: &tokens
            ) { [weak self] in
                guard let self else {
                    return
                }
                if !self.query.isProcessAlive(process.pid) || self.query.processPID(process.id) == nil {
                    self.emitProcessTerminationOnce(process)
                }
            }

            if !query.isProcessAlive(process.pid) || query.processPID(process.id) == nil {
                processAlreadyGone = process
            }
        }

        lock.lock()
        guard !isStopped else {
            lock.unlock()
            createdExitMonitor?.cancel()
            for token in tokens {
                listenerBackend.removeListener(token)
            }
            return
        }
        registeredTokens = tokens
        processExitMonitor = createdExitMonitor
        lock.unlock()

        if let processAlreadyGone {
            queue.async { [weak self] in
                self?.emitProcessTerminationOnce(processAlreadyGone)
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
        let exitMonitor = processExitMonitor
        processExitMonitor = nil
        lock.unlock()

        exitMonitor?.cancel()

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

    private func emit(_ event: AudioSessionMonitorEvent) {
        lock.lock()
        let stopped = isStopped
        lock.unlock()
        guard !stopped else {
            return
        }
        onEvent(event)
    }

    private func emitProcessTerminationOnce(_ process: AudioProcess) {
        lock.lock()
        guard !isStopped, !didEmitProcessTermination else {
            lock.unlock()
            return
        }
        didEmitProcessTermination = true
        lock.unlock()
        onEvent(.targetProcessTerminated(process))
    }
}
