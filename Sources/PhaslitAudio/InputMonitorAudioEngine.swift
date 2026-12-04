import Foundation

/// Current operational state of `InputMonitorAudioEngine`.
public enum InputMonitorEngineState: Equatable, Sendable {
    case stopped
    case running(
        inputDevice: AudioInputDevice,
        outputDevice: AudioOutputDevice,
        bufferSize: InputMonitorBufferSize
    )

    /// Returns `true` when hardware input monitoring is actively streaming audio.
    public var isRunning: Bool {
        if case .running = self {
            return true
        }
        return false
    }

    /// Returns `true` when the engine owns an active monitoring session.
    public var isActive: Bool {
        isRunning
    }

    /// Currently monitored hardware input device, or `nil` when stopped.
    public var activeInputDevice: AudioInputDevice? {
        if case .running(let inputDevice, _, _) = self {
            return inputDevice
        }
        return nil
    }

    /// Output device currently receiving the monitored signal, or `nil` when stopped.
    public var activeOutputDevice: AudioOutputDevice? {
        if case .running(_, let outputDevice, _) = self {
            return outputDevice
        }
        return nil
    }

    /// Active buffer size preset when running, or `nil` when stopped.
    public var activeBufferSize: InputMonitorBufferSize? {
        if case .running(_, _, let bufferSize) = self {
            return bufferSize
        }
        return nil
    }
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
public final class InputMonitorAudioEngine: @unchecked Sendable {
    private let backend: any InputMonitorBackend
    private let permissionChecker: any MicrophonePermissionChecking
    private let deviceCatalog: any AudioInputDeviceCataloging
    /// Lock-free parameter store shared with the active real-time Core Audio IOProc.
    public let controlStore: InputMonitorControlStore

    private let lock = NSLock()
    private var activeSession: (any InputMonitorSession)?
    private var currentState: InputMonitorEngineState = .stopped
    private var currentBufferSize: InputMonitorBufferSize
    private var sessionGeneration: UInt64 = 0

    public init(
        backend: any InputMonitorBackend = CoreAudioInputMonitorBackend(),
        permissionChecker: any MicrophonePermissionChecking = AVFoundationMicrophonePermissionChecker(),
        deviceCatalog: any AudioInputDeviceCataloging = CoreAudioInputDeviceCatalog(),
        controlStore: InputMonitorControlStore = InputMonitorControlStore(),
        bufferSize: InputMonitorBufferSize = .default
    ) {
        self.backend = backend
        self.permissionChecker = permissionChecker
        self.deviceCatalog = deviceCatalog
        self.controlStore = controlStore
        self.currentBufferSize = bufferSize
    }

    deinit {
        stop()
    }

    // MARK: - State & Telemetry

    /// Current operational state of the input monitor engine.
    public var state: InputMonitorEngineState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    /// Configured I/O buffer size preset (`64` / `128` / `256` / `512` samples).
    public var bufferSize: InputMonitorBufferSize {
        lock.lock()
        defer { lock.unlock() }
        return currentBufferSize
    }

    /// Actual Core Audio I/O buffer size in frames applied to the active session, or `nil` when stopped.
    public var actualBufferFrameSize: UInt32? {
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
    public var isUsingAggregateDevice: Bool {
        lock.lock()
        let session = activeSession
        let isRunning = currentState.isRunning
        lock.unlock()
        guard isRunning else {
            return false
        }
        return session?.isAggregateDevice ?? false
    }

    /// Latest pre-gain input level snapshot (peak / RMS / clipping), or `.silent` when stopped.
    public var levelSnapshot: InputMonitorLevelSnapshot {
        lock.lock()
        let session = activeSession
        let isRunning = currentState.isRunning
        lock.unlock()
        guard isRunning else {
            return .silent
        }
        return session?.levelSnapshot ?? .silent
    }

    /// Latest input-to-output round-trip latency metrics, or `nil` when stopped or unavailable.
    public var latencyMetrics: InputMonitorLatencyMetrics? {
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
    public func microphonePermissionStatus() -> MicrophonePermissionStatus {
        permissionChecker.checkStatus()
    }

    /// Requests macOS microphone / hardware audio input authorization if not yet determined.
    public func requestMicrophonePermission() async -> MicrophonePermissionStatus {
        await permissionChecker.requestAccess()
    }

    /// Deep link to System Settings -> Privacy & Security -> Microphone.
    public var microphoneSettingsURL: URL? {
        permissionChecker.systemSettingsURL
    }

    /// Fetches all currently available hardware input devices from the configured catalog.
    public func availableInputDevices() throws -> [AudioInputDevice] {
        do {
            return try deviceCatalog.fetchInputDevices()
        } catch {
            throw InputMonitorError.wrap(error)
        }
    }

    /// Fetches the current system default audio input device, or `nil` if none is configured.
    public func defaultInputDevice() throws -> AudioInputDevice? {
        do {
            return try deviceCatalog.fetchDefaultInputDevice()
        } catch {
            throw InputMonitorError.wrap(error)
        }
    }

    // MARK: - Real-Time Parameters (Lock-Free)

    /// Current monitor control parameters (gain, channel routing, mute).
    public var parameters: InputMonitorParameters {
        controlStore.load()
    }

    /// Replaces all monitor control parameters lock-free without restarting the active session.
    public func updateParameters(_ parameters: InputMonitorParameters) {
        controlStore.store(parameters)
    }

    /// Updates monitor output linear gain (`0.0...2.0`) lock-free with 1-pole smoothing on the audio thread.
    @discardableResult
    public func setGain(_ gain: Float) -> InputMonitorParameters {
        controlStore.update { $0.gain = gain }
    }

    /// Updates Mono / Stereo channel routing lock-free without restarting the active session.
    @discardableResult
    public func setChannelRouting(_ routing: InputMonitorChannelRouting) -> InputMonitorParameters {
        controlStore.update { $0.channelRouting = routing }
    }

    /// Mutes or unmutes monitor output lock-free while preserving live pre-gain input level metering.
    @discardableResult
    public func setMuted(_ isMuted: Bool) -> InputMonitorParameters {
        controlStore.update { $0.isMuted = isMuted }
    }

    // MARK: - Lifecycle

    /// Starts low-latency hardware input monitoring.
    ///
    /// - Parameters:
    ///   - inputDevice: Specific input device to monitor, or `nil` to use the system default input device.
    ///   - bufferSize: Optional I/O buffer size preset override; defaults to the engine's current `bufferSize`.
    /// - Returns: The hardware output device receiving the monitored audio.
    /// - Throws: `InputMonitorError.microphonePermissionDenied` if microphone authorization has not
    ///   been granted, or another `InputMonitorError` if device resolution or Core Audio setup fails.
    @discardableResult
    public func start(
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
        let targetBufferSize = bufferSize ?? currentBufferSize
        sessionGeneration &+= 1
        let targetGeneration = sessionGeneration
        let previousSession = detachActiveSessionLocked()
        currentState = .stopped
        lock.unlock()

        previousSession?.teardown()

        let session: any InputMonitorSession
        do {
            session = try backend.startSession(
                inputDevice: targetInputDevice,
                bufferSize: targetBufferSize,
                controlStore: controlStore
            )
        } catch {
            throw InputMonitorError.wrap(error)
        }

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
        activeSession = session
        currentBufferSize = targetBufferSize
        currentState = newState
        lock.unlock()

        return session.outputDevice
    }

    /// Resolves an input device by persistent Core Audio `uid` via the device catalog and starts monitoring.
    @discardableResult
    public func start(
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
    /// without interrupting audio I/O. Otherwise tears down any active session and starts on `inputDevice`.
    @discardableResult
    public func switchInputDevice(to inputDevice: AudioInputDevice) throws -> AudioOutputDevice {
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
    /// When stopped, stores the new preset for the next `start()`. When running, safely restarts
    /// the monitoring session with the new buffer size; if restart fails, rolls back to the
    /// previous preset and leaves the engine stopped.
    public func setBufferSize(_ newBufferSize: InputMonitorBufferSize) throws {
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

    /// Stops hardware input monitoring and releases all Core Audio resources.
    ///
    /// Safe to call repeatedly even when already stopped.
    public func stop() {
        lock.lock()
        sessionGeneration &+= 1
        let detached = detachActiveSessionLocked()
        currentState = .stopped
        lock.unlock()

        detached?.teardown()
    }

    // MARK: - Private Helpers

    private func detachActiveSessionLocked() -> (any InputMonitorSession)? {
        let session = activeSession
        activeSession = nil
        return session
    }
}
