import Foundation
import PhaslitCoreAudioHAL

/// Reason why an active hardware input monitoring session is being automatically reinitialized.
package enum InputMonitorReconfigurationReason: Equatable, Sendable {
    /// System default audio output device changed (may switch between single-device and aggregate topologies).
    case defaultOutputDeviceChanged
    /// User or application explicitly changed the target output device selection.
    case outputDeviceSelectionChanged
    /// The active output hardware device was unplugged or invalidated.
    case outputDeviceDisconnected
    /// The active input hardware device's nominal sample rate changed.
    case inputSampleRateChanged(previous: Double, current: Double)
    /// The active output hardware device's nominal sample rate changed.
    case outputSampleRateChanged(previous: Double, current: Double)
    /// The active input device's input-scope stream configuration changed.
    case inputStreamConfigurationChanged
    /// The active output device's output-scope stream configuration changed.
    case outputStreamConfigurationChanged
}

/// Current operational state of `InputMonitorAudioEngine`.
package enum InputMonitorEngineState: Equatable, Sendable {
    case stopped
    case running(
        inputDevice: AudioInputDevice,
        outputDevice: AudioOutputDevice,
        bufferSize: InputMonitorBufferSize
    )
    case reconfiguring(
        inputDevice: AudioInputDevice,
        bufferSize: InputMonitorBufferSize,
        reason: InputMonitorReconfigurationReason
    )

    /// Returns `true` when hardware input monitoring is actively streaming audio.
    package var isRunning: Bool {
        if case .running = self {
            return true
        }
        return false
    }

    /// Returns `true` when the engine is automatically reinitializing after a hardware environment change.
    package var isReconfiguring: Bool {
        if case .reconfiguring = self {
            return true
        }
        return false
    }

    /// Returns `true` when the engine owns an active monitoring session or is recovering one.
    package var isActive: Bool {
        switch self {
        case .running, .reconfiguring:
            return true
        case .stopped:
            return false
        }
    }

    /// Currently monitored hardware input device, or `nil` when stopped.
    package var activeInputDevice: AudioInputDevice? {
        switch self {
        case .running(let inputDevice, _, _):
            return inputDevice
        case .reconfiguring(let inputDevice, _, _):
            return inputDevice
        case .stopped:
            return nil
        }
    }

    /// Output device currently receiving the monitored signal, or `nil` when stopped or reconfiguring.
    package var activeOutputDevice: AudioOutputDevice? {
        if case .running(_, let outputDevice, _) = self {
            return outputDevice
        }
        return nil
    }

    /// Active buffer size preset when running or reconfiguring, or `nil` when stopped.
    package var activeBufferSize: InputMonitorBufferSize? {
        switch self {
        case .running(_, _, let bufferSize):
            return bufferSize
        case .reconfiguring(_, let bufferSize, _):
            return bufferSize
        case .stopped:
            return nil
        }
    }
}

/// Asynchronous lifecycle notifications emitted by `InputMonitorAudioEngine`.
package enum InputMonitorEngineEvent: Equatable, Sendable {
    /// Emitted whenever `InputMonitorAudioEngine.state` transitions.
    case stateChanged(InputMonitorEngineState)
    /// Emitted when the actively monitored input device is unplugged or invalidated and monitoring safely stops.
    case inputDeviceDisconnected(AudioInputDevice)
    /// Emitted when automatic reconfiguration succeeds (including single-device <-> Private Aggregate switches).
    case reconfigured(
        reason: InputMonitorReconfigurationReason,
        inputDevice: AudioInputDevice,
        outputDevice: AudioOutputDevice,
        isAggregateDevice: Bool
    )
    /// Emitted when automatic reconfiguration cannot recover and monitoring safely stops.
    case reconfigurationFailed(
        reason: InputMonitorReconfigurationReason,
        error: InputMonitorError
    )
    /// Emitted when an explicitly selected output device was unavailable or unplugged and
    /// monitoring automatically fell back to the system default output device.
    case outputDeviceFallbackToSystemDefault(
        unavailableDeviceUID: String?,
        fallbackDevice: AudioOutputDevice
    )
}

/// Independent low-latency hardware input monitoring engine (`PhaslitAudio`).
///
/// Designed to be instantiated and run independently in parallel with `ProcessTapAudioEngine`
/// and `AudioFilePlaybackEngine` (`AudioInputCoordinator`), routing hardware audio input
/// (such as an electric guitar via USB audio interface) directly to output without STFT DSP.
///
/// Real-time parameters (monitor gain, Mono/Stereo channel routing, mute) are published lock-free
/// via `InputMonitorControlStore` so live adjustments apply immediately on the audio thread
/// without restarting the Core Audio session.
///
/// While running, attaches an `InputMonitorSessionMonitoring` handle to safely stop on active input
/// device disconnection and automatically reinitialize (with debouncing, generation guards, and retries)
/// on default output switches, output disconnections, sample-rate changes, or stream layout changes.
package final class InputMonitorAudioEngine: @unchecked Sendable {
    package static let defaultReconfigurationDebounceInterval: TimeInterval = 0.2
    package static let defaultReconfigurationRetryDelay: TimeInterval = 0.25
    package static let defaultMaxReconfigurationRetries = 2

    private let backend: any InputMonitorBackend
    private let permissionChecker: any MicrophonePermissionChecking
    private let deviceCatalog: any AudioInputDeviceCataloging
    private let monitorFactory: any InputMonitorSessionMonitorFactory
    private let currentOutputDeviceProvider: @Sendable () -> AudioOutputDevice?
    private let reconfigurationDebounceInterval: TimeInterval
    private let reconfigurationRetryDelay: TimeInterval
    private let maxReconfigurationRetries: Int
    private let reconfigurationQueue = DispatchQueue(
        label: "io.github.shota-kamezawa.phaslit.input-monitor-reconfiguration"
    )

    /// Lock-free parameter store shared with the active real-time Core Audio IOProc.
    package let controlStore: InputMonitorControlStore

    private let lock = NSLock()
    private var activeSession: (any InputMonitorSession)?
    private var activeMonitor: (any InputMonitorSessionMonitoring)?
    private var activeInputDevice: AudioInputDevice?
    private var activeOutputDevice: AudioOutputDevice?
    private var currentOutputDeviceSelection: AudioOutputDeviceSelection
    private var pendingOutputDeviceFallback: PendingOutputDeviceFallback?
    private var currentState: InputMonitorEngineState = .stopped
    private var currentBufferSize: InputMonitorBufferSize
    private var sessionGeneration: UInt64 = 0
    private var pendingReconfigurationWorkItem: DispatchWorkItem?
    private var eventHandler: (@Sendable (InputMonitorEngineEvent) -> Void)?

    package init(
        backend: any InputMonitorBackend = CoreAudioInputMonitorBackend(),
        permissionChecker: any MicrophonePermissionChecking = AVFoundationMicrophonePermissionChecker(),
        deviceCatalog: any AudioInputDeviceCataloging = CoreAudioInputDeviceCatalog(),
        controlStore: InputMonitorControlStore = InputMonitorControlStore(),
        bufferSize: InputMonitorBufferSize = .default,
        outputDeviceSelection: AudioOutputDeviceSelection = .systemDefault,
        monitorFactory: (any InputMonitorSessionMonitorFactory)? = nil,
        reconfigurationDebounceInterval: TimeInterval = InputMonitorAudioEngine.defaultReconfigurationDebounceInterval,
        reconfigurationRetryDelay: TimeInterval = InputMonitorAudioEngine.defaultReconfigurationRetryDelay,
        maxReconfigurationRetries: Int = InputMonitorAudioEngine.defaultMaxReconfigurationRetries,
        currentOutputDeviceProvider: @escaping @Sendable () -> AudioOutputDevice? = {
            try? CoreAudioHAL.defaultOutputDevice()
        }
    ) {
        self.backend = backend
        self.permissionChecker = permissionChecker
        self.deviceCatalog = deviceCatalog
        self.controlStore = controlStore
        self.currentBufferSize = bufferSize
        self.currentOutputDeviceSelection = outputDeviceSelection
        if let monitorFactory {
            self.monitorFactory = monitorFactory
        } else if backend is CoreAudioInputMonitorBackend {
            self.monitorFactory = CoreAudioInputMonitorSessionMonitorFactory()
        } else {
            self.monitorFactory = NoOpInputMonitorSessionMonitorFactory()
        }
        self.reconfigurationDebounceInterval = max(0, reconfigurationDebounceInterval)
        self.reconfigurationRetryDelay = max(0, reconfigurationRetryDelay)
        self.maxReconfigurationRetries = max(0, maxReconfigurationRetries)
        self.currentOutputDeviceProvider = currentOutputDeviceProvider
    }

    deinit {
        setEventHandler(nil)
        stop()
    }

    // MARK: - Event Subscription

    /// Registers or clears the callback invoked when engine state changes asynchronously
    /// (input disconnection, device-switch recovery, or reconfiguration failure).
    package func setEventHandler(_ handler: (@Sendable (InputMonitorEngineEvent) -> Void)?) {
        lock.lock()
        eventHandler = handler
        lock.unlock()
    }

    // MARK: - State & Telemetry

    /// Current operational state of the input monitor engine.
    package var state: InputMonitorEngineState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    /// Active output device selection (defaults to `.systemDefault`).
    package var outputDeviceSelection: AudioOutputDeviceSelection {
        lock.lock()
        defer { lock.unlock() }
        return currentOutputDeviceSelection
    }

    /// Updates the target output device selection.
    ///
    /// When stopped, stores the selection for the next `start(...)`. When running or
    /// reconfiguring, schedules a debounced reconfiguration while preserving the active input
    /// device, buffer size, and lock-free gain / channel routing / mute parameters.
    package func setOutputDeviceSelection(_ selection: AudioOutputDeviceSelection) {
        lock.lock()
        guard currentOutputDeviceSelection != selection else {
            lock.unlock()
            return
        }
        currentOutputDeviceSelection = selection
        pendingOutputDeviceFallback = nil
        let isRunning = currentState.isRunning
        let isActive = currentState.isActive
        let inputDevice = activeInputDevice
        let currentOutput = activeOutputDevice
        let generation = sessionGeneration
        let bufferSize = currentBufferSize
        lock.unlock()

        guard isActive, let inputDevice else {
            return
        }

        if isRunning, let currentOutput,
            isSelectionTargetingCurrentDevice(selection, currentDevice: currentOutput)
        {
            lock.lock()
            let stillSameSession =
                sessionGeneration == generation
                && currentState.isRunning
                && currentOutputDeviceSelection == selection
            lock.unlock()
            if stillSameSession {
                attachMonitor(
                    generation: generation,
                    inputDevice: inputDevice,
                    outputDevice: currentOutput,
                    followDefaultOutputDevice: selection.isSystemDefault
                )
                return
            }
        }

        scheduleReconfiguration(
            generation: generation,
            inputDevice: inputDevice,
            bufferSize: bufferSize,
            reason: .outputDeviceSelectionChanged,
            tearDownSessionImmediately: false
        )
    }

    /// Configured I/O buffer size preset (`64` / `128` / `256` / `512` samples).
    package var bufferSize: InputMonitorBufferSize {
        lock.lock()
        defer { lock.unlock() }
        return currentBufferSize
    }

    /// Actual Core Audio I/O buffer size in frames applied to the active session, or `nil` when not running.
    package var actualBufferFrameSize: UInt32? {
        lock.lock()
        let session = activeSession
        let isRunning = currentState.isRunning
        lock.unlock()
        guard isRunning else {
            return nil
        }
        return session?.actualBufferFrameSize
    }

    /// Whether the active monitoring session uses a Private Aggregate Device (distinct input/output devices).
    package var isUsingAggregateDevice: Bool {
        lock.lock()
        let session = activeSession
        let isRunning = currentState.isRunning
        lock.unlock()
        guard isRunning else {
            return false
        }
        return session?.isAggregateDevice ?? false
    }

    /// Latest pre-gain input level snapshot (peak / RMS / clipping), or `.silent` when not running.
    package var levelSnapshot: InputMonitorLevelSnapshot {
        lock.lock()
        let session = activeSession
        let isRunning = currentState.isRunning
        lock.unlock()
        guard isRunning else {
            return .silent
        }
        return session?.levelSnapshot ?? .silent
    }

    /// Latest input-to-output round-trip latency metrics, or `nil` when not running or unavailable.
    package var latencyMetrics: InputMonitorLatencyMetrics? {
        lock.lock()
        let session = activeSession
        let isRunning = currentState.isRunning
        lock.unlock()
        guard isRunning else {
            return nil
        }
        return session?.latencyMetrics
    }

    // MARK: - Permission & Input Device Catalog

    /// Returns the current macOS microphone / hardware audio input authorization status without prompting.
    package func microphonePermissionStatus() -> MicrophonePermissionStatus {
        permissionChecker.checkStatus()
    }

    /// Requests macOS microphone / hardware audio input authorization if not yet determined.
    package func requestMicrophonePermission() async -> MicrophonePermissionStatus {
        await permissionChecker.requestAccess()
    }

    /// Deep link to System Settings -> Privacy & Security -> Microphone.
    package var microphoneSettingsURL: URL? {
        permissionChecker.systemSettingsURL
    }

    /// Fetches all currently available hardware input devices from the configured catalog.
    package func availableInputDevices() throws -> [AudioInputDevice] {
        do {
            return try deviceCatalog.fetchInputDevices()
        } catch {
            throw InputMonitorError.wrap(error)
        }
    }

    /// Fetches the current system default audio input device, or `nil` if none is configured.
    package func defaultInputDevice() throws -> AudioInputDevice? {
        do {
            return try deviceCatalog.fetchDefaultInputDevice()
        } catch {
            throw InputMonitorError.wrap(error)
        }
    }

    // MARK: - Real-Time Parameters (Lock-Free)

    /// Current monitor control parameters (gain, channel routing, mute).
    package var parameters: InputMonitorParameters {
        controlStore.load()
    }

    /// Replaces all monitor control parameters lock-free without restarting the active session.
    package func updateParameters(_ parameters: InputMonitorParameters) {
        controlStore.store(parameters)
    }

    /// Updates monitor output linear gain (`0.0...2.0`) lock-free with 1-pole smoothing on the audio thread.
    @discardableResult
    package func setGain(_ gain: Float) -> InputMonitorParameters {
        controlStore.update { $0.gain = gain }
    }

    /// Updates Mono / Stereo channel routing lock-free without restarting the active session.
    @discardableResult
    package func setChannelRouting(_ routing: InputMonitorChannelRouting) -> InputMonitorParameters {
        controlStore.update { $0.channelRouting = routing }
    }

    /// Mutes or unmutes monitor output lock-free while preserving live pre-gain input level metering.
    @discardableResult
    package func setMuted(_ isMuted: Bool) -> InputMonitorParameters {
        controlStore.update { $0.isMuted = isMuted }
    }

    // MARK: - Lifecycle

    /// Starts low-latency hardware input monitoring.
    ///
    /// If another session is already active or reconfiguring, it is completely torn down
    /// (and any pending reconfiguration is cancelled) before starting the new session.
    ///
    /// - Parameters:
    ///   - inputDevice: Specific input device to monitor, or `nil` to use the system default input device.
    ///   - bufferSize: Optional I/O buffer size preset override; defaults to the engine's current `bufferSize`.
    /// - Returns: The hardware output device receiving the monitored audio.
    /// - Throws: `InputMonitorError.microphonePermissionDenied` if microphone authorization has not
    ///   been granted, or another `InputMonitorError` if device resolution or Core Audio setup fails.
    @discardableResult
    package func start(
        inputDevice: AudioInputDevice? = nil,
        bufferSize: InputMonitorBufferSize? = nil
    ) throws -> AudioOutputDevice {
        let permissionStatus = permissionChecker.checkStatus()
        guard permissionStatus.isAuthorized else {
            stop()
            throw InputMonitorError.microphonePermissionDenied(status: permissionStatus)
        }

        let targetInputDevice: AudioInputDevice
        if let inputDevice {
            targetInputDevice = inputDevice
        } else {
            let resolvedDefault: AudioInputDevice?
            do {
                resolvedDefault = try deviceCatalog.fetchDefaultInputDevice()
            } catch {
                stop()
                throw InputMonitorError.wrap(error)
            }
            guard let resolvedDefault else {
                stop()
                throw InputMonitorError.noDefaultInputDevice
            }
            targetInputDevice = resolvedDefault
        }

        lock.lock()
        let wasActive = currentState != .stopped
        let targetBufferSize = bufferSize ?? currentBufferSize
        let requestedSelection = currentOutputDeviceSelection
        sessionGeneration &+= 1
        let targetGeneration = sessionGeneration
        let detached = detachActiveResourcesLocked()
        currentState = .stopped
        let failureHandler = wasActive ? eventHandler : nil
        lock.unlock()

        cleanupDetachedResources(detached)

        let session: any InputMonitorSession
        do {
            session = try backend.startSession(
                inputDevice: targetInputDevice,
                bufferSize: targetBufferSize,
                controlStore: controlStore,
                outputDeviceSelection: requestedSelection
            )
        } catch {
            failureHandler?(.stateChanged(.stopped))
            throw InputMonitorError.wrap(error)
        }

        let resolution = session.outputDeviceResolution
        let newState = InputMonitorEngineState.running(
            inputDevice: session.inputDevice,
            outputDevice: session.outputDevice,
            bufferSize: targetBufferSize
        )

        lock.lock()
        guard sessionGeneration == targetGeneration else {
            lock.unlock()
            session.teardown()
            return session.outputDevice
        }
        let selectionChangedDuringStart = currentOutputDeviceSelection != requestedSelection
        if resolution.didFallbackToSystemDefault, !selectionChangedDuringStart {
            currentOutputDeviceSelection = .systemDefault
        }
        let sessionFollowsDefault = resolution.didFallbackToSystemDefault || requestedSelection.isSystemDefault
        activeSession = session
        activeInputDevice = session.inputDevice
        activeOutputDevice = session.outputDevice
        currentBufferSize = targetBufferSize
        currentState = newState
        let handler = eventHandler
        lock.unlock()

        attachMonitor(
            generation: targetGeneration,
            inputDevice: session.inputDevice,
            outputDevice: session.outputDevice,
            followDefaultOutputDevice: sessionFollowsDefault
        )
        if resolution.didFallbackToSystemDefault, !selectionChangedDuringStart {
            handler?(
                .outputDeviceFallbackToSystemDefault(
                    unavailableDeviceUID: resolution.unavailableDeviceUID,
                    fallbackDevice: session.outputDevice
                )
            )
        }
        handler?(.stateChanged(newState))
        if selectionChangedDuringStart {
            scheduleReconfiguration(
                generation: targetGeneration,
                inputDevice: session.inputDevice,
                bufferSize: targetBufferSize,
                reason: .outputDeviceSelectionChanged,
                tearDownSessionImmediately: false
            )
        }
        return session.outputDevice
    }

    /// Resolves an input device by persistent Core Audio `uid` via the device catalog and starts monitoring.
    @discardableResult
    package func start(
        inputDeviceUID: String,
        bufferSize: InputMonitorBufferSize? = nil
    ) throws -> AudioOutputDevice {
        let permissionStatus = permissionChecker.checkStatus()
        guard permissionStatus.isAuthorized else {
            stop()
            throw InputMonitorError.microphonePermissionDenied(status: permissionStatus)
        }

        let devices = try availableInputDevices()
        guard let matched = devices.first(where: { $0.uid == inputDeviceUID }) else {
            stop()
            throw InputMonitorError.inputDeviceUnavailable(name: inputDeviceUID)
        }

        return try start(inputDevice: matched, bufferSize: bufferSize)
    }

    /// Switches monitoring to `inputDevice`.
    ///
    /// If already running on the same device (`id` and `uid`), returns the active output device
    /// without interrupting audio I/O. Otherwise tears down any active or reconfiguring session
    /// and starts on `inputDevice`.
    @discardableResult
    package func switchInputDevice(to inputDevice: AudioInputDevice) throws -> AudioOutputDevice {
        lock.lock()
        if case .running(let activeInput, let activeOutput, _) = currentState,
            activeInput.id == inputDevice.id,
            activeInput.uid == inputDevice.uid
        {
            lock.unlock()
            return activeOutput
        }
        lock.unlock()

        return try start(inputDevice: inputDevice)
    }

    /// Updates the I/O buffer size preset (`64` / `128` / `256` / `512` samples).
    ///
    /// When stopped, stores the new preset for the next `start()`. When running or reconfiguring,
    /// safely restarts the monitoring session with the new buffer size; if restart fails, rolls back
    /// to the previous preset and leaves the engine stopped.
    package func setBufferSize(_ newBufferSize: InputMonitorBufferSize) throws {
        lock.lock()
        let previousBufferSize = currentBufferSize
        guard newBufferSize != previousBufferSize else {
            lock.unlock()
            return
        }
        let activeInput = currentState.activeInputDevice
        if activeInput == nil {
            currentBufferSize = newBufferSize
            lock.unlock()
            return
        }
        lock.unlock()

        guard let inputDevice = activeInput else {
            return
        }

        do {
            _ = try start(inputDevice: inputDevice, bufferSize: newBufferSize)
        } catch {
            lock.lock()
            currentBufferSize = previousBufferSize
            lock.unlock()
            throw error
        }
    }

    /// Stops hardware input monitoring, cancels any pending reconfiguration, and releases all
    /// Core Audio resources and HAL property listeners.
    ///
    /// Safe to call repeatedly even when already stopped.
    package func stop() {
        lock.lock()
        let wasActive = currentState != .stopped
        sessionGeneration &+= 1
        let detached = detachActiveResourcesLocked()
        currentState = .stopped
        let handler = wasActive ? eventHandler : nil
        lock.unlock()

        cleanupDetachedResources(detached)
        handler?(.stateChanged(.stopped))
    }

    // MARK: - Session Monitoring & Reconfiguration

    private func attachMonitor(
        generation: UInt64,
        inputDevice: AudioInputDevice,
        outputDevice: AudioOutputDevice,
        followDefaultOutputDevice: Bool
    ) {
        let monitor = monitorFactory.startMonitoring(
            inputDevice: inputDevice,
            outputDevice: outputDevice,
            followDefaultOutputDevice: followDefaultOutputDevice
        ) { [weak self] event in
            self?.handleMonitorEvent(event, generation: generation)
        }

        lock.lock()
        if sessionGeneration == generation {
            let previousMonitor = activeMonitor
            activeMonitor = monitor
            lock.unlock()
            previousMonitor?.stop()
        } else {
            lock.unlock()
            monitor.stop()
        }
    }

    private func handleMonitorEvent(_ event: InputMonitorSessionMonitorEvent, generation: UInt64) {
        switch event {
        case .inputDeviceDisconnected(let disconnectedDevice):
            handleInputDeviceDisconnected(disconnectedDevice, generation: generation)

        case .defaultOutputDeviceChanged:
            lock.lock()
            guard sessionGeneration == generation,
                currentOutputDeviceSelection.isSystemDefault,
                let inputDevice = activeInputDevice,
                let currentOutput = activeOutputDevice
            else {
                lock.unlock()
                return
            }
            let bufferSize = currentBufferSize
            let alreadyReconfiguring = currentState.isReconfiguring
            lock.unlock()

            if !alreadyReconfiguring,
                let observedOutput = currentOutputDeviceProvider(),
                isEquivalentOutputDevice(currentOutput, observedOutput)
            {
                return
            }
            scheduleReconfiguration(
                generation: generation,
                inputDevice: inputDevice,
                bufferSize: bufferSize,
                reason: .defaultOutputDeviceChanged,
                tearDownSessionImmediately: false
            )

        case .outputDeviceDisconnected(let deviceID):
            lock.lock()
            guard sessionGeneration == generation,
                let inputDevice = activeInputDevice,
                let currentOutput = activeOutputDevice
            else {
                lock.unlock()
                return
            }
            if inputDevice.id == deviceID {
                lock.unlock()
                handleInputDeviceDisconnected(inputDevice, generation: generation)
                return
            }
            guard currentOutput.id == deviceID else {
                lock.unlock()
                return
            }
            if case .device(let pinnedUID) = currentOutputDeviceSelection {
                currentOutputDeviceSelection = .systemDefault
                let trimmed = pinnedUID.trimmingCharacters(in: .whitespacesAndNewlines)
                pendingOutputDeviceFallback = PendingOutputDeviceFallback(
                    unavailableDeviceUID: trimmed.isEmpty ? nil : trimmed
                )
            }
            let bufferSize = currentBufferSize
            lock.unlock()

            scheduleReconfiguration(
                generation: generation,
                inputDevice: inputDevice,
                bufferSize: bufferSize,
                reason: .outputDeviceDisconnected,
                tearDownSessionImmediately: true
            )

        case .inputDeviceSampleRateChanged(let deviceID, let newSampleRate):
            lock.lock()
            guard sessionGeneration == generation,
                let inputDevice = activeInputDevice,
                inputDevice.id == deviceID
            else {
                lock.unlock()
                return
            }
            let bufferSize = currentBufferSize
            let alreadyReconfiguring = currentState.isReconfiguring
            let previousRate = inputDevice.sampleRate
            lock.unlock()

            if !alreadyReconfiguring, newSampleRate > 0, previousRate > 0,
                abs(newSampleRate - previousRate) < 1e-3
            {
                return
            }
            scheduleReconfiguration(
                generation: generation,
                inputDevice: inputDevice,
                bufferSize: bufferSize,
                reason: .inputSampleRateChanged(previous: previousRate, current: newSampleRate),
                tearDownSessionImmediately: false
            )

        case .outputDeviceSampleRateChanged(let deviceID, let newSampleRate):
            lock.lock()
            guard sessionGeneration == generation,
                let inputDevice = activeInputDevice,
                let currentOutput = activeOutputDevice,
                currentOutput.id == deviceID
            else {
                lock.unlock()
                return
            }
            if case .reconfiguring(_, _, reason: .outputDeviceDisconnected) = currentState {
                lock.unlock()
                return
            }
            let bufferSize = currentBufferSize
            let alreadyReconfiguring = currentState.isReconfiguring
            let previousRate = currentOutput.sampleRate
            lock.unlock()

            if !alreadyReconfiguring, newSampleRate > 0, previousRate > 0,
                abs(newSampleRate - previousRate) < 1e-3
            {
                return
            }
            scheduleReconfiguration(
                generation: generation,
                inputDevice: inputDevice,
                bufferSize: bufferSize,
                reason: .outputSampleRateChanged(previous: previousRate, current: newSampleRate),
                tearDownSessionImmediately: false
            )

        case .inputDeviceConfigurationChanged(let deviceID):
            lock.lock()
            guard sessionGeneration == generation,
                let inputDevice = activeInputDevice,
                inputDevice.id == deviceID
            else {
                lock.unlock()
                return
            }
            let bufferSize = currentBufferSize
            lock.unlock()

            scheduleReconfiguration(
                generation: generation,
                inputDevice: inputDevice,
                bufferSize: bufferSize,
                reason: .inputStreamConfigurationChanged,
                tearDownSessionImmediately: false
            )

        case .outputDeviceConfigurationChanged(let deviceID):
            lock.lock()
            guard sessionGeneration == generation,
                let inputDevice = activeInputDevice,
                let currentOutput = activeOutputDevice,
                currentOutput.id == deviceID
            else {
                lock.unlock()
                return
            }
            if case .reconfiguring(_, _, reason: .outputDeviceDisconnected) = currentState {
                lock.unlock()
                return
            }
            let bufferSize = currentBufferSize
            lock.unlock()

            scheduleReconfiguration(
                generation: generation,
                inputDevice: inputDevice,
                bufferSize: bufferSize,
                reason: .outputStreamConfigurationChanged,
                tearDownSessionImmediately: false
            )
        }
    }

    private func handleInputDeviceDisconnected(
        _ disconnectedDevice: AudioInputDevice,
        generation: UInt64
    ) {
        lock.lock()
        guard sessionGeneration == generation,
            let currentInput = activeInputDevice,
            currentInput.id == disconnectedDevice.id
        else {
            lock.unlock()
            return
        }
        sessionGeneration &+= 1
        let detached = detachActiveResourcesLocked()
        currentState = .stopped
        let handler = eventHandler
        lock.unlock()

        cleanupDetachedResources(detached)
        handler?(.inputDeviceDisconnected(disconnectedDevice))
        handler?(.stateChanged(.stopped))
    }

    private func scheduleReconfiguration(
        generation: UInt64,
        inputDevice: AudioInputDevice,
        bufferSize: InputMonitorBufferSize,
        reason: InputMonitorReconfigurationReason,
        tearDownSessionImmediately: Bool
    ) {
        let reconfiguringState = InputMonitorEngineState.reconfiguring(
            inputDevice: inputDevice,
            bufferSize: bufferSize,
            reason: reason
        )
        let workItem = DispatchWorkItem { [weak self] in
            self?.performReconfiguration(
                generation: generation,
                inputDevice: inputDevice,
                bufferSize: bufferSize,
                reason: reason,
                attempt: 0
            )
        }

        lock.lock()
        guard sessionGeneration == generation else {
            lock.unlock()
            return
        }
        let previousWorkItem = pendingReconfigurationWorkItem
        pendingReconfigurationWorkItem = workItem
        let immediateSession: (any InputMonitorSession)?
        if tearDownSessionImmediately {
            immediateSession = activeSession
            activeSession = nil
        } else {
            immediateSession = nil
        }
        currentState = reconfiguringState
        let handler = eventHandler
        lock.unlock()

        previousWorkItem?.cancel()
        immediateSession?.teardown()
        handler?(.stateChanged(reconfiguringState))

        enqueue(workItem: workItem, delay: reconfigurationDebounceInterval)
    }

    private func performReconfiguration(
        generation: UInt64,
        inputDevice: AudioInputDevice,
        bufferSize: InputMonitorBufferSize,
        reason: InputMonitorReconfigurationReason,
        attempt: Int
    ) {
        lock.lock()
        guard sessionGeneration == generation else {
            lock.unlock()
            return
        }
        let requestedSelection = currentOutputDeviceSelection
        let oldSession = activeSession
        let oldMonitor = activeMonitor
        activeSession = nil
        activeMonitor = nil
        pendingReconfigurationWorkItem = nil
        lock.unlock()

        // Stop the monitor before tearing down the session so destroying a temporary Private
        // Aggregate Device cannot feed spurious HAL device-list notifications back into oldMonitor.
        oldMonitor?.stop()
        oldSession?.teardown()

        let permissionStatus = permissionChecker.checkStatus()
        guard permissionStatus.isAuthorized else {
            finishReconfigurationFailure(
                generation: generation,
                reason: reason,
                error: .microphonePermissionDenied(status: permissionStatus)
            )
            return
        }

        do {
            let newSession = try backend.startSession(
                inputDevice: inputDevice,
                bufferSize: bufferSize,
                controlStore: controlStore,
                outputDeviceSelection: requestedSelection
            )
            let resolution = newSession.outputDeviceResolution
            let newState = InputMonitorEngineState.running(
                inputDevice: newSession.inputDevice,
                outputDevice: newSession.outputDevice,
                bufferSize: bufferSize
            )

            lock.lock()
            guard sessionGeneration == generation else {
                lock.unlock()
                newSession.teardown()
                return
            }
            let selectionChangedDuringReconfig = currentOutputDeviceSelection != requestedSelection
            let consumedPendingFallback = pendingOutputDeviceFallback
            pendingOutputDeviceFallback = nil
            if resolution.didFallbackToSystemDefault, !selectionChangedDuringReconfig {
                currentOutputDeviceSelection = .systemDefault
            }
            let sessionFollowsDefault = resolution.didFallbackToSystemDefault || requestedSelection.isSystemDefault
            let shouldRescheduleForNewSelection =
                selectionChangedDuringReconfig && pendingReconfigurationWorkItem == nil
            activeSession = newSession
            activeInputDevice = newSession.inputDevice
            activeOutputDevice = newSession.outputDevice
            currentBufferSize = bufferSize
            currentState = newState
            let handler = eventHandler
            lock.unlock()

            attachMonitor(
                generation: generation,
                inputDevice: newSession.inputDevice,
                outputDevice: newSession.outputDevice,
                followDefaultOutputDevice: sessionFollowsDefault
            )
            handler?(
                .reconfigured(
                    reason: reason,
                    inputDevice: newSession.inputDevice,
                    outputDevice: newSession.outputDevice,
                    isAggregateDevice: newSession.isAggregateDevice
                )
            )
            if !selectionChangedDuringReconfig {
                if let consumedPendingFallback {
                    handler?(
                        .outputDeviceFallbackToSystemDefault(
                            unavailableDeviceUID: consumedPendingFallback.unavailableDeviceUID,
                            fallbackDevice: newSession.outputDevice
                        )
                    )
                } else if resolution.didFallbackToSystemDefault {
                    handler?(
                        .outputDeviceFallbackToSystemDefault(
                            unavailableDeviceUID: resolution.unavailableDeviceUID,
                            fallbackDevice: newSession.outputDevice
                        )
                    )
                }
            }
            handler?(.stateChanged(newState))
            if shouldRescheduleForNewSelection {
                scheduleReconfiguration(
                    generation: generation,
                    inputDevice: newSession.inputDevice,
                    bufferSize: bufferSize,
                    reason: .outputDeviceSelectionChanged,
                    tearDownSessionImmediately: false
                )
            }
        } catch {
            let monitorError = InputMonitorError.wrap(error)
            if monitorError.isRetryableOnReconfiguration, attempt < maxReconfigurationRetries {
                let retryWorkItem = DispatchWorkItem { [weak self] in
                    self?.performReconfiguration(
                        generation: generation,
                        inputDevice: inputDevice,
                        bufferSize: bufferSize,
                        reason: reason,
                        attempt: attempt + 1
                    )
                }

                lock.lock()
                guard sessionGeneration == generation else {
                    lock.unlock()
                    return
                }
                pendingReconfigurationWorkItem = retryWorkItem
                lock.unlock()

                enqueue(workItem: retryWorkItem, delay: reconfigurationRetryDelay)
                return
            }

            finishReconfigurationFailure(
                generation: generation,
                reason: reason,
                error: monitorError
            )
        }
    }

    private func finishReconfigurationFailure(
        generation: UInt64,
        reason: InputMonitorReconfigurationReason,
        error: InputMonitorError
    ) {
        lock.lock()
        guard sessionGeneration == generation else {
            lock.unlock()
            return
        }
        sessionGeneration &+= 1
        let detached = detachActiveResourcesLocked()
        currentState = .stopped
        let handler = eventHandler
        lock.unlock()

        cleanupDetachedResources(detached)
        handler?(.reconfigurationFailed(reason: reason, error: error))
        handler?(.stateChanged(.stopped))
    }

    private func enqueue(workItem: DispatchWorkItem, delay: TimeInterval) {
        if delay <= 0 {
            reconfigurationQueue.async(execute: workItem)
        } else {
            reconfigurationQueue.asyncAfter(deadline: .now() + delay, execute: workItem)
        }
    }

    private func isSelectionTargetingCurrentDevice(
        _ selection: AudioOutputDeviceSelection,
        currentDevice: AudioOutputDevice
    ) -> Bool {
        switch selection {
        case .device(let rawUID):
            let trimmed = rawUID.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && currentDevice.uid == trimmed
        case .systemDefault:
            guard let observedDefault = currentOutputDeviceProvider() else {
                return false
            }
            return isEquivalentOutputDevice(currentDevice, observedDefault)
        }
    }

    private func isEquivalentOutputDevice(
        _ lhs: AudioOutputDevice,
        _ rhs: AudioOutputDevice
    ) -> Bool {
        guard lhs.id == rhs.id, lhs.uid == rhs.uid else {
            return false
        }
        if lhs.sampleRate > 0, rhs.sampleRate > 0 {
            return abs(lhs.sampleRate - rhs.sampleRate) < 1e-3
        }
        return true
    }

    // MARK: - Private Helpers

    private struct PendingOutputDeviceFallback {
        let unavailableDeviceUID: String?
    }

    private struct DetachedResources {
        let session: (any InputMonitorSession)?
        let monitor: (any InputMonitorSessionMonitoring)?
        let workItem: DispatchWorkItem?
    }

    private func detachActiveResourcesLocked() -> DetachedResources {
        let detached = DetachedResources(
            session: activeSession,
            monitor: activeMonitor,
            workItem: pendingReconfigurationWorkItem
        )
        activeSession = nil
        activeMonitor = nil
        activeInputDevice = nil
        activeOutputDevice = nil
        pendingOutputDeviceFallback = nil
        pendingReconfigurationWorkItem = nil
        return detached
    }

    private func cleanupDetachedResources(_ detached: DetachedResources) {
        detached.workItem?.cancel()
        detached.monitor?.stop()
        detached.session?.teardown()
    }
}
