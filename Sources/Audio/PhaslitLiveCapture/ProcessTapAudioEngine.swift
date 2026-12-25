import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP

/// Opaque handle owning a detached Process Tap that can be reattached to a replacement session's
/// Aggregate Device without unmuting the tapped process.
///
/// Implementations must guarantee that `invalidate()` is idempotent and that deallocation releases
/// the underlying tap handle if it was not transferred to a new session.
package protocol ReusableProcessTap: AnyObject, Sendable {
    /// Destroys the underlying Process Tap and releases its resources. Idempotent.
    func invalidate()
}

/// Active passthrough session handle owned by `ProcessTapAudioEngine`.
package protocol AudioPassthroughSession: AnyObject, Sendable {
    /// Output device currently receiving the passthrough audio.
    var outputDevice: AudioOutputDevice { get }
    /// Resolution details describing the active output device and whether startup fell back
    /// from an unavailable explicit UID to the system default device.
    var outputDeviceResolution: AudioOutputDeviceResolution { get }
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
    /// Smoothly mutes audio output while keeping the Process Tap active so tapped processes stay
    /// muted during an output-device reconfiguration handoff.
    func beginMutedHandoff()
    /// Waits until the audio I/O callback has completed the muted handoff fade-out and is emitting
    /// exact silence, or until `timeout` expires / `shouldCancel` returns `true`.
    func waitUntilMutedHandoffSilent(timeout: TimeInterval, shouldCancel: @Sendable () -> Bool)
    /// Stops audio I/O and destroys the Aggregate Device while detaching the Process Tap so it can
    /// be reused by a replacement session. Returns `nil` when tap reuse is not supported.
    func teardownAndDetachReusableTap() -> (any ReusableProcessTap)?
    /// Stops audio I/O and releases all underlying resources (IOProc, Aggregate Device, Process Tap).
    /// Must be safe to call multiple times (idempotent).
    func teardown()
}

extension AudioPassthroughSession {
    package var outputDeviceResolution: AudioOutputDeviceResolution {
        AudioOutputDeviceResolution(device: outputDevice)
    }

    package var latencyMetrics: LiveCaptureLatencyMetrics? {
        nil
    }

    package var pitchShiftLatencyInfo: LivePitchShiftLatencyInfo? {
        nil
    }

    package func updateDSPConfiguration(_ configuration: DSPConfiguration) throws -> Bool {
        false
    }

    package func beginMutedHandoff() {}

    package func waitUntilMutedHandoffSilent(timeout: TimeInterval, shouldCancel: @Sendable () -> Bool) {}

    package func teardownAndDetachReusableTap() -> (any ReusableProcessTap)? {
        teardown()
        return nil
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
    /// Updates the STFT / DSP configuration used for subsequent sessions.
    func updateDSPConfiguration(_ configuration: DSPConfiguration)
    /// Updates live pitch transposition lock-free for active and subsequent sessions.
    func setPitchTranspose(_ transpose: PitchTranspose)
    /// Enables or bypasses live pitch transposition lock-free while preserving the semitone value.
    func setPitchTransposeEnabled(_ enabled: Bool)
    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession
    func startSession(
        for source: AudioCaptureSource,
        outputDeviceSelection: AudioOutputDeviceSelection
    ) throws -> any AudioPassthroughSession
    func startSession(
        for source: AudioCaptureSource,
        outputDeviceSelection: AudioOutputDeviceSelection,
        reusingTap reusableTap: (any ReusableProcessTap)?
    ) throws -> any AudioPassthroughSession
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

    package func updateDSPConfiguration(_ configuration: DSPConfiguration) {}

    package func setPitchTranspose(_ transpose: PitchTranspose) {}

    package func setPitchTransposeEnabled(_ enabled: Bool) {}

    package func startSession(
        for source: AudioCaptureSource,
        outputDeviceSelection: AudioOutputDeviceSelection
    ) throws -> any AudioPassthroughSession {
        try startSession(for: source)
    }

    package func startSession(
        for source: AudioCaptureSource,
        outputDeviceSelection: AudioOutputDeviceSelection,
        reusingTap reusableTap: (any ReusableProcessTap)?
    ) throws -> any AudioPassthroughSession {
        reusableTap?.invalidate()
        return try startSession(for: source, outputDeviceSelection: outputDeviceSelection)
    }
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
    package static let defaultHandoffMuteTimeout: TimeInterval = 0.04

    private let backend: any AudioPassthroughBackend
    private let monitorFactory: any AudioSessionMonitorFactory
    private let currentOutputDeviceProvider: @Sendable () -> AudioOutputDevice?
    private let reconfigurationDebounceInterval: TimeInterval
    private let reconfigurationRetryDelay: TimeInterval
    private let maxReconfigurationRetries: Int
    private let reconfigurationQueue = DispatchQueue(label: "io.github.shota-kamezawa.phaslit.audio-reconfiguration")

    private let lock = NSLock()
    private var activeSession: (any AudioPassthroughSession)?
    private var retainedReusableTap: (any ReusableProcessTap)?
    private var activeMonitor: (any AudioSessionMonitoring)?
    private var activeSource: AudioCaptureSource?
    private var activeOutputDevice: AudioOutputDevice?
    private var currentOutputDeviceSelection: AudioOutputDeviceSelection
    private var pendingOutputDeviceFallback: PendingOutputDeviceFallback?
    private var currentState: AudioEngineState = .stopped
    private var sessionGeneration: UInt64 = 0
    private var pendingReconfigurationWorkItem: DispatchWorkItem?
    private var eventHandler: (@Sendable (AudioEngineEvent) -> Void)?

    package init(
        backend: any AudioPassthroughBackend = CoreAudioPassthroughBackend(),
        monitorFactory: (any AudioSessionMonitorFactory)? = nil,
        outputDeviceSelection: AudioOutputDeviceSelection = .systemDefault,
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
        self.currentOutputDeviceSelection = outputDeviceSelection
        self.reconfigurationDebounceInterval = max(0, reconfigurationDebounceInterval)
        self.reconfigurationRetryDelay = max(0, reconfigurationRetryDelay)
        self.maxReconfigurationRetries = max(0, maxReconfigurationRetries)
        self.currentOutputDeviceProvider = currentOutputDeviceProvider
    }

    package convenience init(
        dspConfiguration: DSPConfiguration,
        spectralProcessor: (any StereoSpectralProcessor)? = nil
    ) {
        self.init(
            backend: CoreAudioPassthroughBackend(
                dspConfiguration: dspConfiguration,
                spectralProcessor: spectralProcessor
            )
        )
    }

    /// Creates an audio engine whose Core Audio sessions run `SpatialIsolationProcessor`
    /// connected lock-free to `parameterStore`.
    package convenience init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        parameterStore: SpatialParameterStore,
        smoothingFactor: Float = SpatialIsolationProcessor.defaultSmoothingFactor,
        spectrumBuffer: SpatialSpectrumBuffer? = nil
    ) {
        self.init(
            backend: CoreAudioPassthroughBackend(
                dspConfiguration: dspConfiguration,
                parameterStore: parameterStore,
                smoothingFactor: smoothingFactor,
                spectrumBuffer: spectrumBuffer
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

    /// Active output device selection (defaults to `.systemDefault`).
    package var outputDeviceSelection: AudioOutputDeviceSelection {
        lock.lock()
        defer { lock.unlock() }
        return currentOutputDeviceSelection
    }

    /// Updates the target output device selection.
    ///
    /// When stopped, stores the selection for the next `start(source:)`. When running or
    /// reconfiguring, schedules a debounced reconfiguration while preserving the active capture
    /// source, DSP configuration, and pitch-shift state.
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
        let source = activeSource
        let currentDevice = activeOutputDevice
        let generation = sessionGeneration
        lock.unlock()

        guard isActive, let source else {
            return
        }

        if isRunning, let currentDevice,
            isSelectionTargetingCurrentDevice(selection, currentDevice: currentDevice)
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
                    source: source,
                    outputDevice: currentDevice,
                    followDefaultOutputDevice: selection.isSystemDefault
                )
                return
            }
        }

        scheduleReconfiguration(
            generation: generation,
            source: source,
            reason: .outputDeviceSelectionChanged,
            tearDownSessionImmediately: false
        )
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
        let requestedSelection = currentOutputDeviceSelection
        let detached = detachActiveResourcesLocked()
        currentState = .stopped
        lock.unlock()

        cleanupDetachedResources(detached)

        let session = try backend.startSession(for: source, outputDeviceSelection: requestedSelection)
        let resolution = session.outputDeviceResolution
        let newState = AudioEngineState.running(source: source, outputDevice: session.outputDevice)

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
        activeSource = source
        activeOutputDevice = session.outputDevice
        currentState = newState
        let handler = eventHandler
        lock.unlock()

        attachMonitor(
            generation: targetGeneration,
            source: source,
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
                source: source,
                reason: .outputDeviceSelectionChanged,
                tearDownSessionImmediately: false
            )
        }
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
        outputDevice: AudioOutputDevice,
        followDefaultOutputDevice: Bool
    ) {
        let monitor = monitorFactory.startMonitoring(
            source: source,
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

    private func handleMonitorEvent(_ event: AudioSessionMonitorEvent, generation: UInt64) {
        switch event {
        case .targetProcessTerminated(let process):
            handleTargetProcessTerminated(process, generation: generation)

        case .defaultOutputDeviceChanged:
            lock.lock()
            guard sessionGeneration == generation,
                currentOutputDeviceSelection.isSystemDefault,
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
            if case .reconfiguring(_, reason: .outputDeviceDisconnected) = currentState {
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
            if case .device(let pinnedUID) = currentOutputDeviceSelection {
                currentOutputDeviceSelection = .systemDefault
                let trimmed = pinnedUID.trimmingCharacters(in: .whitespacesAndNewlines)
                pendingOutputDeviceFallback = PendingOutputDeviceFallback(
                    unavailableDeviceUID: trimmed.isEmpty ? nil : trimmed
                )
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
            if case .reconfiguring(_, reason: .outputDeviceDisconnected) = currentState {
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
        if let immediateSession {
            let detachedTap = immediateSession.teardownAndDetachReusableTap()
            if let detachedTap {
                var previousTapToInvalidate: (any ReusableProcessTap)?
                lock.lock()
                // If a concurrent reconfiguration has already established a new session, retaining this tap would leave both activeSession and the tap alive.
                if sessionGeneration == generation, activeSession == nil {
                    previousTapToInvalidate = retainedReusableTap
                    retainedReusableTap = detachedTap
                } else {
                    previousTapToInvalidate = detachedTap
                }
                lock.unlock()
                previousTapToInvalidate?.invalidate()
            }
        }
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
        let requestedSelection = currentOutputDeviceSelection
        let oldSession = activeSession
        let existingReusableTap = retainedReusableTap
        let oldMonitor = activeMonitor
        activeSession = nil
        retainedReusableTap = nil
        activeMonitor = nil
        pendingReconfigurationWorkItem = nil
        lock.unlock()

        oldMonitor?.stop()
        let tapToReuse: (any ReusableProcessTap)?
        if let oldSession {
            existingReusableTap?.invalidate()
            // Fade out the active output to exact silence, then detach the muted Process Tap
            // so the tapped process remains continuously muted while rebuilding the Aggregate Device.
            oldSession.beginMutedHandoff()
            oldSession.waitUntilMutedHandoffSilent(timeout: Self.defaultHandoffMuteTimeout) { [weak self] in
                guard let self else {
                    return true
                }
                return !self.isCurrentGeneration(generation)
            }
            tapToReuse = oldSession.teardownAndDetachReusableTap()
        } else {
            tapToReuse = existingReusableTap
        }

        guard isCurrentGeneration(generation) else {
            tapToReuse?.invalidate()
            return
        }

        do {
            let newSession = try backend.startSession(
                for: source,
                outputDeviceSelection: requestedSelection,
                reusingTap: tapToReuse
            )
            let resolution = newSession.outputDeviceResolution
            let newState = AudioEngineState.running(source: source, outputDevice: newSession.outputDevice)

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
            // Leaving a tap retained by a concurrent output-device removal would leave only the source mute active while the new session is running.
            let staleRetainedTap: (any ReusableProcessTap)?
            if let existing = retainedReusableTap, existing !== tapToReuse {
                staleRetainedTap = existing
            } else {
                staleRetainedTap = nil
            }
            retainedReusableTap = nil
            activeSession = newSession
            activeSource = source
            activeOutputDevice = newSession.outputDevice
            currentState = newState
            let handler = eventHandler
            lock.unlock()

            staleRetainedTap?.invalidate()
            attachMonitor(
                generation: generation,
                source: source,
                outputDevice: newSession.outputDevice,
                followDefaultOutputDevice: sessionFollowsDefault
            )
            handler?(.reconfigured(reason: reason, outputDevice: newSession.outputDevice))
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
                    source: source,
                    reason: .outputDeviceSelectionChanged,
                    tearDownSessionImmediately: false
                )
            }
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

                var previousTapToInvalidate: (any ReusableProcessTap)?
                lock.lock()
                guard sessionGeneration == generation else {
                    lock.unlock()
                    tapToReuse?.invalidate()
                    return
                }
                // When tapToReuse is nil, do not discard or overwrite a tap retained by a concurrent removal.
                if let tapToReuse {
                    if let existing = retainedReusableTap, existing !== tapToReuse {
                        previousTapToInvalidate = existing
                    }
                    retainedReusableTap = tapToReuse
                }
                pendingReconfigurationWorkItem = retryWorkItem
                lock.unlock()

                previousTapToInvalidate?.invalidate()
                enqueue(workItem: retryWorkItem, delay: reconfigurationRetryDelay)
                return
            }

            tapToReuse?.invalidate()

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

    private func isCurrentGeneration(_ generation: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return sessionGeneration == generation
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

    private struct PendingOutputDeviceFallback {
        let unavailableDeviceUID: String?
    }

    private struct DetachedResources {
        let session: (any AudioPassthroughSession)?
        let reusableTap: (any ReusableProcessTap)?
        let monitor: (any AudioSessionMonitoring)?
        let workItem: DispatchWorkItem?
    }

    private func detachActiveResourcesLocked() -> DetachedResources {
        let detached = DetachedResources(
            session: activeSession,
            reusableTap: retainedReusableTap,
            monitor: activeMonitor,
            workItem: pendingReconfigurationWorkItem
        )
        activeSession = nil
        retainedReusableTap = nil
        activeMonitor = nil
        activeSource = nil
        activeOutputDevice = nil
        pendingOutputDeviceFallback = nil
        pendingReconfigurationWorkItem = nil
        return detached
    }

    private func cleanupDetachedResources(_ detached: DetachedResources) {
        detached.workItem?.cancel()
        detached.monitor?.stop()
        detached.session?.teardown()
        detached.reusableTap?.invalidate()
    }
}
