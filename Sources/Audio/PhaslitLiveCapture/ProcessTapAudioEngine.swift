import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP

/// Active passthrough session handle owned by `ProcessTapAudioEngine`.
package protocol AudioPassthroughSession: AnyObject, Sendable {
    /// Output device currently receiving the passthrough audio.
    var outputDevice: AudioOutputDevice { get }
    /// Live latency metrics for this session, or `nil` when unavailable.
    var latencyMetrics: LiveCaptureLatencyMetrics? { get }
    /// Pitch-shift stage activation state and configured lookahead latency, or `nil` when unavailable.
    var pitchShiftLatencyInfo: LivePitchShiftLatencyInfo? { get }
    /// Updates the active session's STFT / DSP configuration in place without tearing down
    /// the underlying Process Tap, Aggregate Device, or running IOProc.
    ///
    /// - Returns: `true` if updated in place, or `false` if this session does not support
    ///   in-place updates and requires a full restart fallback.
    func updateDSPConfiguration(_ configuration: DSPConfiguration) throws -> Bool
    /// Stops audio I/O and releases all underlying resources (IOProc, Aggregate Device, Process Tap).
    /// Must be safe to call multiple times (idempotent).
    func teardown()
}

extension AudioPassthroughSession {
    package var latencyMetrics: LiveCaptureLatencyMetrics? {
        nil
    }

    package var pitchShiftLatencyInfo: LivePitchShiftLatencyInfo? {
        nil
    }

    package func updateDSPConfiguration(_ configuration: DSPConfiguration) throws -> Bool {
        false
    }
}

/// Backend responsible for creating Core Audio Process Tap passthrough sessions.
package protocol AudioPassthroughBackend: Sendable {
    /// Active STFT / DSP configuration used for newly created sessions.
    var dspConfiguration: DSPConfiguration { get }
    /// Active semitone pitch transposition applied after STFT spatial processing.
    var pitchTranspose: PitchTranspose { get }
    /// Whether the live pitch-shift stage is enabled (`false` = bypassed).
    var isPitchTransposeEnabled: Bool { get }
    /// Active preset-independent main playback volume and mute parameters.
    var playbackVolume: PlaybackVolumeParameters { get }
    /// Updates the STFT / DSP configuration used for subsequent sessions.
    func updateDSPConfiguration(_ configuration: DSPConfiguration)
    /// Updates live pitch transposition lock-free for active and subsequent sessions.
    func setPitchTranspose(_ transpose: PitchTranspose)
    /// Enables or bypasses live pitch transposition lock-free while preserving the semitone value.
    func setPitchTransposeEnabled(_ enabled: Bool)
    /// Updates main playback volume and mute state lock-free for active and subsequent sessions.
    func setPlaybackVolume(_ parameters: PlaybackVolumeParameters)
    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession
}

extension AudioPassthroughBackend {
    package var dspConfiguration: DSPConfiguration {
        DSPConfiguration()
    }

    package var pitchTranspose: PitchTranspose {
        .zero
    }

    package var isPitchTransposeEnabled: Bool {
        false
    }

    package var playbackVolume: PlaybackVolumeParameters {
        PlaybackVolumeParameters()
    }

    package func updateDSPConfiguration(_ configuration: DSPConfiguration) {}

    package func setPitchTranspose(_ transpose: PitchTranspose) {}

    package func setPitchTransposeEnabled(_ enabled: Bool) {}

    package func setPlaybackVolume(_ parameters: PlaybackVolumeParameters) {}
}

/// Manages the lifecycle of Core Audio Process Tap passthrough playback.
///
/// Guarantees that at most one capture session is active at a time, that active taps and aggregate
/// devices are reliably torn down on `stop()`, source switch, target process exit, or `deinit`,
/// and that output device switches or sample-rate changes trigger safe reinitialization.
package final class ProcessTapAudioEngine: @unchecked Sendable {
    package static let defaultReconfigurationDebounceInterval: TimeInterval = 0.2
    package static let defaultReconfigurationRetryDelay: TimeInterval = 0.25
    package static let defaultMaxReconfigurationRetries = 2

    private let backend: any AudioPassthroughBackend
    private let monitorFactory: any AudioSessionMonitorFactory
    private let currentOutputDeviceProvider: @Sendable () -> AudioOutputDevice?
    private let reconfigurationDebounceInterval: TimeInterval
    private let reconfigurationRetryDelay: TimeInterval
    private let maxReconfigurationRetries: Int
    private let reconfigurationQueue = DispatchQueue(label: "io.github.shota-kamezawa.phaslit.audio-reconfiguration")

    private let lock = NSLock()
    private var activeSession: (any AudioPassthroughSession)?
    private var activeMonitor: (any AudioSessionMonitoring)?
    private var activeSource: AudioCaptureSource?
    private var activeOutputDevice: AudioOutputDevice?
    private var currentState: AudioEngineState = .stopped
    private var sessionGeneration: UInt64 = 0
    private var pendingReconfigurationWorkItem: DispatchWorkItem?
    private var eventHandler: (@Sendable (AudioEngineEvent) -> Void)?

    package init(
        backend: any AudioPassthroughBackend = CoreAudioPassthroughBackend(),
        monitorFactory: (any AudioSessionMonitorFactory)? = nil,
        reconfigurationDebounceInterval: TimeInterval = ProcessTapAudioEngine.defaultReconfigurationDebounceInterval,
        reconfigurationRetryDelay: TimeInterval = ProcessTapAudioEngine.defaultReconfigurationRetryDelay,
        maxReconfigurationRetries: Int = ProcessTapAudioEngine.defaultMaxReconfigurationRetries,
        currentOutputDeviceProvider: @escaping @Sendable () -> AudioOutputDevice? = {
            try? CoreAudioHAL.defaultOutputDevice()
        }
    ) {
        self.backend = backend
        if let monitorFactory {
            self.monitorFactory = monitorFactory
        } else if backend is CoreAudioPassthroughBackend {
            self.monitorFactory = CoreAudioSessionMonitorFactory()
        } else {
            self.monitorFactory = NoOpAudioSessionMonitorFactory()
        }
        self.reconfigurationDebounceInterval = max(0, reconfigurationDebounceInterval)
        self.reconfigurationRetryDelay = max(0, reconfigurationRetryDelay)
        self.maxReconfigurationRetries = max(0, maxReconfigurationRetries)
        self.currentOutputDeviceProvider = currentOutputDeviceProvider
    }

    package convenience init(
        dspConfiguration: DSPConfiguration,
        spectralProcessor: (any StereoSpectralProcessor)? = nil,
        playbackVolumeStore: PlaybackVolumeStore = PlaybackVolumeStore()
    ) {
        self.init(
            backend: CoreAudioPassthroughBackend(
                dspConfiguration: dspConfiguration,
                spectralProcessor: spectralProcessor,
                playbackVolumeStore: playbackVolumeStore
            )
        )
    }

    /// Creates an audio engine whose Core Audio sessions run `SpatialIsolationProcessor`
    /// connected lock-free to `parameterStore`.
    package convenience init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        parameterStore: SpatialParameterStore,
        smoothingFactor: Float = SpatialIsolationProcessor.defaultSmoothingFactor,
        spectrumBuffer: SpatialSpectrumBuffer? = nil,
        playbackVolumeStore: PlaybackVolumeStore = PlaybackVolumeStore()
    ) {
        self.init(
            backend: CoreAudioPassthroughBackend(
                dspConfiguration: dspConfiguration,
                parameterStore: parameterStore,
                smoothingFactor: smoothingFactor,
                spectrumBuffer: spectrumBuffer,
                playbackVolumeStore: playbackVolumeStore
            )
        )
    }

    deinit {
        stop()
    }

    /// Registers or clears the callback invoked when engine state changes asynchronously
    /// (device switch recovery, reconfiguration failure, or target process termination).
    package func setEventHandler(_ handler: (@Sendable (AudioEngineEvent) -> Void)?) {
        lock.lock()
        eventHandler = handler
        lock.unlock()
    }

    /// Current engine state.
    package var state: AudioEngineState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    /// Active STFT / DSP configuration used by this engine.
    package var dspConfiguration: DSPConfiguration {
        backend.dspConfiguration
    }

    /// Active pitch transposition clamped to `PitchTranspose.semitoneRange` (±12 semitones).
    package var pitchTranspose: PitchTranspose {
        backend.pitchTranspose
    }

    /// Whether the live pitch-shift stage is enabled (`false` = bypassed).
    package var isPitchTransposeEnabled: Bool {
        backend.isPitchTransposeEnabled
    }

    /// Active preset-independent main playback volume and mute parameters.
    package var playbackVolume: PlaybackVolumeParameters {
        backend.playbackVolume
    }

    /// Latest latency metrics for the active capture session, or `nil` when not running.
    package var latencyMetrics: LiveCaptureLatencyMetrics? {
        lock.lock()
        let session = activeSession
        let isRunning = currentState.isRunning
        lock.unlock()
        guard isRunning else {
            return nil
        }
        return session?.latencyMetrics
    }

    /// Pitch-shift stage activation state and lookahead latency for the active session, or `nil` when not running.
    package var pitchShiftLatencyInfo: LivePitchShiftLatencyInfo? {
        lock.lock()
        let session = activeSession
        let isRunning = currentState.isRunning
        lock.unlock()
        guard isRunning else {
            return nil
        }
        return session?.pitchShiftLatencyInfo
    }

    /// Updates live pitch transposition lock-free without restarting the capture session.
    package func setPitchTranspose(_ transpose: PitchTranspose) {
        backend.setPitchTranspose(transpose)
    }

    /// Enables or bypasses live pitch transposition lock-free without restarting the capture session.
    package func setPitchTransposeEnabled(_ enabled: Bool) {
        backend.setPitchTransposeEnabled(enabled)
    }

    /// Updates main playback volume and mute state lock-free without restarting the capture session.
    package func setPlaybackVolume(_ parameters: PlaybackVolumeParameters) {
        backend.setPlaybackVolume(parameters)
    }

    /// Updates the STFT / DSP configuration (such as FFT / hop size).
    ///
    /// When a capture session is active, updates the session's DSP pipeline in place without
    /// tearing down the Process Tap or Aggregate Device (preventing temporary unmuting of raw
    /// target audio). Falls back to restarting the session only for sessions that do not support
    /// in-place updates.
    package func updateDSPConfiguration(_ configuration: DSPConfiguration) throws {
        guard configuration.supportsPerfectReconstruction else {
            throw AudioCaptureError.unsupportedAudioFormat(
                description:
                    "Invalid DSP configuration (fftSize: \(configuration.fftSize), hopSize: \(configuration.hopSize))"
            )
        }
        let previous = backend.dspConfiguration
        guard configuration != previous else {
            return
        }

        lock.lock()
        let capturedGeneration = sessionGeneration
        let sessionToUpdate = activeSession
        let sourceToRestart = activeSource
        let stateSnapshot = currentState
        lock.unlock()

        backend.updateDSPConfiguration(configuration)

        guard stateSnapshot.isActive, let source = sourceToRestart else {
            return
        }

        if let sessionToUpdate {
            do {
                if try sessionToUpdate.updateDSPConfiguration(configuration) {
                    return
                }
            } catch {
                backend.updateDSPConfiguration(previous)
                throw error
            }
        }

        // Preserve any pending reconfiguration flow so it starts with the updated configuration.
        if stateSnapshot.isReconfiguring {
            return
        }

        lock.lock()
        let shouldFallbackRestart = (sessionGeneration == capturedGeneration) && currentState.isRunning
        lock.unlock()
        guard shouldFallbackRestart else {
            return
        }

        do {
            _ = try start(source: source)
        } catch {
            backend.updateDSPConfiguration(previous)
            throw error
        }
    }

    /// Starts audio passthrough for the specified source.
    ///
    /// If another session is already active or reconfiguring, it is completely torn down
    /// before starting the new session.
    @discardableResult
    package func start(source: AudioCaptureSource) throws -> AudioOutputDevice {
        lock.lock()
        sessionGeneration &+= 1
        let targetGeneration = sessionGeneration
        let detached = detachActiveResourcesLocked()
        currentState = .stopped
        lock.unlock()

        cleanupDetachedResources(detached)

        let session = try backend.startSession(for: source)
        let newState = AudioEngineState.running(source: source, outputDevice: session.outputDevice)

        lock.lock()
        guard sessionGeneration == targetGeneration else {
            lock.unlock()
            session.teardown()
            return session.outputDevice
        }
        activeSession = session
        activeSource = source
        activeOutputDevice = session.outputDevice
        currentState = newState
        let handler = eventHandler
        lock.unlock()

        attachMonitor(
            generation: targetGeneration,
            source: source,
            outputDevice: session.outputDevice
        )
        handler?(.stateChanged(newState))
        return session.outputDevice
    }

    /// Stops audio passthrough and restores original playback for any tapped processes.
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
        source: AudioCaptureSource,
        outputDevice: AudioOutputDevice
    ) {
        let monitor = monitorFactory.startMonitoring(
            source: source,
            outputDevice: outputDevice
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

    private func handleMonitorEvent(_ event: AudioSessionMonitorEvent, generation: UInt64) {
        switch event {
        case .targetProcessTerminated(let process):
            handleTargetProcessTerminated(process, generation: generation)

        case .defaultOutputDeviceChanged:
            lock.lock()
            guard sessionGeneration == generation,
                let source = activeSource,
                let currentDevice = activeOutputDevice
            else {
                lock.unlock()
                return
            }
            let alreadyReconfiguring = currentState.isReconfiguring
            lock.unlock()

            if !alreadyReconfiguring, let observedDevice = currentOutputDeviceProvider(),
                isEquivalentOutputDevice(currentDevice, observedDevice)
            {
                return
            }
            scheduleReconfiguration(
                generation: generation,
                source: source,
                reason: .defaultOutputDeviceChanged,
                tearDownSessionImmediately: false
            )

        case .outputDeviceSampleRateChanged(let deviceID, let newSampleRate):
            lock.lock()
            guard sessionGeneration == generation,
                let source = activeSource,
                let currentDevice = activeOutputDevice,
                currentDevice.id == deviceID
            else {
                lock.unlock()
                return
            }
            let alreadyReconfiguring = currentState.isReconfiguring
            let previousRate = currentDevice.sampleRate
            lock.unlock()

            if !alreadyReconfiguring, newSampleRate > 0, previousRate > 0,
                abs(newSampleRate - previousRate) < 1e-3
            {
                return
            }
            scheduleReconfiguration(
                generation: generation,
                source: source,
                reason: .sampleRateChanged(previous: previousRate, current: newSampleRate),
                tearDownSessionImmediately: false
            )

        case .outputDeviceDisconnected(let deviceID):
            lock.lock()
            guard sessionGeneration == generation,
                let source = activeSource,
                let currentDevice = activeOutputDevice,
                currentDevice.id == deviceID
            else {
                lock.unlock()
                return
            }
            lock.unlock()

            scheduleReconfiguration(
                generation: generation,
                source: source,
                reason: .outputDeviceDisconnected,
                tearDownSessionImmediately: true
            )

        case .outputDeviceConfigurationChanged(let deviceID):
            lock.lock()
            guard sessionGeneration == generation,
                let source = activeSource,
                let currentDevice = activeOutputDevice,
                currentDevice.id == deviceID
            else {
                lock.unlock()
                return
            }
            lock.unlock()

            scheduleReconfiguration(
                generation: generation,
                source: source,
                reason: .streamConfigurationChanged,
                tearDownSessionImmediately: false
            )
        }
    }

    private func handleTargetProcessTerminated(_ process: AudioProcess, generation: UInt64) {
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
        handler?(.targetProcessTerminated(process))
        handler?(.stateChanged(.stopped))
    }

    private func scheduleReconfiguration(
        generation: UInt64,
        source: AudioCaptureSource,
        reason: AudioReconfigurationReason,
        tearDownSessionImmediately: Bool
    ) {
        let reconfiguringState = AudioEngineState.reconfiguring(source: source, reason: reason)
        let workItem = DispatchWorkItem { [weak self] in
            self?.performReconfiguration(
                generation: generation,
                source: source,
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
        let immediateSession: (any AudioPassthroughSession)?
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
        source: AudioCaptureSource,
        reason: AudioReconfigurationReason,
        attempt: Int
    ) {
        lock.lock()
        guard sessionGeneration == generation else {
            lock.unlock()
            return
        }
        let oldSession = activeSession
        let oldMonitor = activeMonitor
        activeSession = nil
        activeMonitor = nil
        pendingReconfigurationWorkItem = nil
        lock.unlock()

        oldMonitor?.stop()
        oldSession?.teardown()

        do {
            let newSession = try backend.startSession(for: source)
            let newState = AudioEngineState.running(source: source, outputDevice: newSession.outputDevice)

            lock.lock()
            guard sessionGeneration == generation else {
                lock.unlock()
                newSession.teardown()
                return
            }
            activeSession = newSession
            activeSource = source
            activeOutputDevice = newSession.outputDevice
            currentState = newState
            let handler = eventHandler
            lock.unlock()

            attachMonitor(
                generation: generation,
                source: source,
                outputDevice: newSession.outputDevice
            )
            handler?(.reconfigured(reason: reason, outputDevice: newSession.outputDevice))
            handler?(.stateChanged(newState))
        } catch {
            let captureError = AudioCaptureError.wrap(error)
            if captureError.isRetryableOnReconfiguration, attempt < maxReconfigurationRetries {
                let retryWorkItem = DispatchWorkItem { [weak self] in
                    self?.performReconfiguration(
                        generation: generation,
                        source: source,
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
            handler?(.reconfigurationFailed(reason: reason, error: captureError))
            handler?(.stateChanged(.stopped))
        }
    }

    private func enqueue(workItem: DispatchWorkItem, delay: TimeInterval) {
        if delay <= 0 {
            reconfigurationQueue.async(execute: workItem)
        } else {
            reconfigurationQueue.asyncAfter(deadline: .now() + delay, execute: workItem)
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

    private struct DetachedResources {
        let session: (any AudioPassthroughSession)?
        let monitor: (any AudioSessionMonitoring)?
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
        activeSource = nil
        activeOutputDevice = nil
        pendingReconfigurationWorkItem = nil
        return detached
    }

    private func cleanupDetachedResources(_ detached: DetachedResources) {
        detached.workItem?.cancel()
        detached.monitor?.stop()
        detached.session?.teardown()
    }
}
