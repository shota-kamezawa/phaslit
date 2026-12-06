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
}

private final class NoOpSessionMonitor: AudioSessionMonitoring {
    func stop() {}
}

/// Live Core Audio HAL + POSIX kqueue monitor factory for production sessions.
package final class CoreAudioSessionMonitorFactory: AudioSessionMonitorFactory {
    package init() {}

    package func startMonitoring(
        source: AudioCaptureSource,
        outputDevice: AudioOutputDevice,
        onEvent: @escaping @Sendable (AudioSessionMonitorEvent) -> Void
    ) -> any AudioSessionMonitoring {
        let monitor = CoreAudioSessionMonitor(
            source: source,
            outputDevice: outputDevice,
            onEvent: onEvent
        )
        monitor.start()
        return monitor
    }
}

/// Observes Core Audio HAL output device properties and target process exit for a single session.
private final class CoreAudioSessionMonitor: AudioSessionMonitoring, @unchecked Sendable {
    private struct RegisteredListener {
        let objectID: AudioObjectID
        let address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }

    private let source: AudioCaptureSource
    private let outputDevice: AudioOutputDevice
    private let onEvent: @Sendable (AudioSessionMonitorEvent) -> Void
    private let queue = DispatchQueue(label: "io.github.shota-kamezawa.phaslit.session-monitor")
    private let lock = NSLock()

    private var listeners: [RegisteredListener] = []
    private var processExitSource: (any DispatchSourceProcess)?
    private var isStopped = false
    private var didEmitProcessTermination = false

    init(
        source: AudioCaptureSource,
        outputDevice: AudioOutputDevice,
        onEvent: @escaping @Sendable (AudioSessionMonitorEvent) -> Void
    ) {
        self.source = source
        self.outputDevice = outputDevice
        self.onEvent = onEvent
    }

    deinit {
        stop()
    }

    func start() {
        lock.lock()
        guard !isStopped else {
            lock.unlock()
            return
        }

        // 1. Default output device switches (e.g., Built-in Speakers <-> Headphones / USB DAC).
        registerListenerLocked(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice,
            scope: kAudioObjectPropertyScopeGlobal
        ) { [weak self] in
            self?.emit(.defaultOutputDeviceChanged)
        }

        // 2. Sample rate changes on the active output hardware device.
        let deviceID = outputDevice.id
        registerListenerLocked(
            objectID: deviceID,
            selector: kAudioDevicePropertyNominalSampleRate,
            scope: kAudioObjectPropertyScopeGlobal
        ) { [weak self] in
            let rate = CoreAudioHAL.nominalSampleRate(for: deviceID) ?? 0
            self?.emit(.outputDeviceSampleRateChanged(deviceID: deviceID, sampleRate: rate))
        }

        // 3. Disconnection / invalidation of the active output hardware device.
        registerListenerLocked(
            objectID: deviceID,
            selector: kAudioDevicePropertyDeviceIsAlive,
            scope: kAudioObjectPropertyScopeGlobal
        ) { [weak self] in
            if !CoreAudioHAL.isDeviceAlive(deviceID) {
                self?.emit(.outputDeviceDisconnected(deviceID: deviceID))
            }
        }

        // 4. Stream layout changes on the active output device (e.g., mono <-> stereo).
        registerListenerLocked(
            objectID: deviceID,
            selector: kAudioDevicePropertyStreamConfiguration,
            scope: kAudioDevicePropertyScopeOutput
        ) { [weak self] in
            self?.emit(.outputDeviceConfigurationChanged(deviceID: deviceID))
        }

        // 5. Target application termination detection when tapping a specific process.
        var processAlreadyGone: AudioProcess?
        if case .process(let process) = source {
            let exitSource = DispatchSource.makeProcessSource(
                identifier: process.pid,
                eventMask: .exit,
                queue: queue
            )
            exitSource.setEventHandler { [weak self] in
                self?.emitProcessTerminationOnce(process)
            }
            processExitSource = exitSource
            exitSource.resume()

            // Fallback HAL process list check in case the process object vanishes from Core Audio.
            registerListenerLocked(
                objectID: AudioObjectID(kAudioObjectSystemObject),
                selector: kAudioHardwarePropertyProcessObjectList,
                scope: kAudioObjectPropertyScopeGlobal
            ) { [weak self] in
                if !Self.isProcessAlive(process.pid) || CoreAudioHAL.processPID(for: process.id) == nil {
                    self?.emitProcessTerminationOnce(process)
                }
            }

            if !Self.isProcessAlive(process.pid) || CoreAudioHAL.processPID(for: process.id) == nil {
                processAlreadyGone = process
            }
        }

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

        let registeredListeners = listeners
        listeners.removeAll()
        let exitSource = processExitSource
        processExitSource = nil
        lock.unlock()

        exitSource?.cancel()

        for listener in registeredListeners {
            var mutableAddress = listener.address
            AudioObjectRemovePropertyListenerBlock(
                listener.objectID,
                &mutableAddress,
                queue,
                listener.block
            )
        }
    }

    // MARK: - Private Helpers

    private func registerListenerLocked(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope,
        handler: @escaping @Sendable () -> Void
    ) {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            handler()
        }
        let status = AudioObjectAddPropertyListenerBlock(objectID, &address, queue, block)
        if status == noErr {
            listeners.append(
                RegisteredListener(
                    objectID: objectID,
                    address: address,
                    block: block
                )
            )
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

    private static func isProcessAlive(_ pid: pid_t) -> Bool {
        if kill(pid, 0) == 0 {
            return true
        }
        return errno != ESRCH
    }
}
