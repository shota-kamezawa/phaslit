import CPhaslitAtomics
import CoreAudio
import Foundation
import PhaslitDSP

/// Active passthrough session handle owned by `ProcessTapAudioEngine`.
public protocol AudioPassthroughSession: AnyObject, Sendable {
    /// Output device currently receiving the passthrough audio.
    var outputDevice: AudioOutputDevice { get }
    /// Live latency metrics for this session, or `nil` when unavailable.
    var latencyMetrics: LiveCaptureLatencyMetrics? { get }
    /// Stops audio I/O and releases all underlying resources (IOProc, Aggregate Device, Process Tap).
    /// Must be safe to call multiple times (idempotent).
    func teardown()
}

extension AudioPassthroughSession {
    public var latencyMetrics: LiveCaptureLatencyMetrics? {
        nil
    }
}

/// Backend responsible for creating Core Audio Process Tap passthrough sessions.
public protocol AudioPassthroughBackend: Sendable {
    /// Active STFT / DSP configuration used for newly created sessions.
    var dspConfiguration: DSPConfiguration { get }
    /// Updates the STFT / DSP configuration used for subsequent sessions.
    func updateDSPConfiguration(_ configuration: DSPConfiguration)
    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession
}

extension AudioPassthroughBackend {
    public var dspConfiguration: DSPConfiguration {
        DSPConfiguration()
    }

    public func updateDSPConfiguration(_ configuration: DSPConfiguration) {}
}

/// Manages the lifecycle of Core Audio Process Tap passthrough playback.
///
/// Guarantees that at most one capture session is active at a time, that active taps and aggregate
/// devices are reliably torn down on `stop()`, source switch, target process exit, or `deinit`,
/// and that output device switches or sample-rate changes trigger safe reinitialization.
public final class ProcessTapAudioEngine: @unchecked Sendable {
    public static let defaultReconfigurationDebounceInterval: TimeInterval = 0.2
    public static let defaultReconfigurationRetryDelay: TimeInterval = 0.25
    public static let defaultMaxReconfigurationRetries = 2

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

    public init(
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

    public convenience init(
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
    public convenience init(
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
    public func setEventHandler(_ handler: (@Sendable (AudioEngineEvent) -> Void)?) {
        lock.lock()
        eventHandler = handler
        lock.unlock()
    }

    /// Current engine state.
    public var state: AudioEngineState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    /// Active STFT / DSP configuration used by this engine.
    public var dspConfiguration: DSPConfiguration {
        backend.dspConfiguration
    }

    /// Latest latency metrics for the active capture session, or `nil` when not running.
    public var latencyMetrics: LiveCaptureLatencyMetrics? {
        lock.lock()
        let session = activeSession
        let isRunning = currentState.isRunning
        lock.unlock()
        guard isRunning else {
            return nil
        }
        return session?.latencyMetrics
    }

    /// Updates the STFT / DSP configuration (such as FFT / hop size) and safely reinitializes
    /// the active capture session when running or reconfiguring.
    public func updateDSPConfiguration(_ configuration: DSPConfiguration) throws {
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
        let sourceToRestart = activeSource
        let wasActive = currentState.isActive
        lock.unlock()

        backend.updateDSPConfiguration(configuration)

        guard wasActive, let source = sourceToRestart else {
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
    public func start(source: AudioCaptureSource) throws -> AudioOutputDevice {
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
    public func stop() {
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

/// Real-time render context passed as `inClientData` to the Core Audio IOProc.
///
/// Holds pre-allocated, unmanaged references so the IO callback performs zero heap allocations,
/// zero locks, and zero Swift ARC traffic. Ownership is released strictly after `AudioDeviceStop`
/// completes in `CoreAudioPassthroughSession.teardown()` or setup rollback.
private struct PassthroughRenderContext {
    let layout: PassthroughLayout
    let sampleRate: Double
    let pipeline: Unmanaged<StereoSTFTPipeline>
    let scratch: Unmanaged<StereoRenderScratch>
    let latencySnapshot: UnsafeMutablePointer<PhaslitAtomicLatencySnapshot>
}

/// C-compatible Core Audio IOProc callback executing on the real-time audio thread.
private let passthroughIOProc: AudioDeviceIOProc = {
    _, _, inInputData, inInputTime, outOutputData, inOutputTime, inClientData in
    guard let inClientData else {
        return noErr
    }
    let context = inClientData.assumingMemoryBound(to: PassthroughRenderContext.self)
    let routedFrames = AudioBufferRouter.routeWithPipeline(
        input: inInputData,
        output: outOutputData,
        layout: context.pointee.layout,
        pipeline: context.pointee.pipeline.takeUnretainedValue(),
        scratch: context.pointee.scratch.takeUnretainedValue()
    )
    let inFlags = inInputTime.pointee.mFlags
    let outFlags = inOutputTime.pointee.mFlags
    if inFlags.contains(.sampleTimeValid) && outFlags.contains(.sampleTimeValid) {
        let deltaFrames = inOutputTime.pointee.mSampleTime - inInputTime.pointee.mSampleTime
        if deltaFrames.isFinite && deltaFrames >= 0 {
            phaslit_atomic_latency_store(
                context.pointee.latencySnapshot,
                deltaFrames,
                context.pointee.sampleRate,
                UInt32(max(0, routedFrames)),
                true
            )
        }
    }
    return noErr
}

/// Live Core Audio Process Tap + Aggregate Device backend.
public final class CoreAudioPassthroughBackend: AudioPassthroughBackend, @unchecked Sendable {
    private let configLock = NSLock()
    private var currentDSPConfiguration: DSPConfiguration
    private let spectralProcessorFactory: @Sendable (DSPConfiguration, Double) -> (any StereoSpectralProcessor)?

    public var dspConfiguration: DSPConfiguration {
        configLock.lock()
        defer { configLock.unlock() }
        return currentDSPConfiguration
    }

    public init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        spectralProcessor: (any StereoSpectralProcessor)? = nil
    ) {
        self.currentDSPConfiguration = dspConfiguration
        self.spectralProcessorFactory = { _, _ in spectralProcessor }
    }

    /// Creates a backend that constructs a fresh `SpatialIsolationProcessor` bound to
    /// `parameterStore` and optional `spectrumBuffer` for each capture session.
    public init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        parameterStore: SpatialParameterStore,
        smoothingFactor: Float = SpatialIsolationProcessor.defaultSmoothingFactor,
        spectrumBuffer: SpatialSpectrumBuffer? = nil
    ) {
        self.currentDSPConfiguration = dspConfiguration
        self.spectralProcessorFactory = { configuration, sampleRate in
            let analyzer = spectrumBuffer.map {
                SpatialSpectrumAnalyzer(
                    fftSize: configuration.fftSize,
                    sampleRate: sampleRate,
                    buffer: $0
                )
            }
            return SpatialIsolationProcessor(
                parameterStore: parameterStore,
                smoothingFactor: smoothingFactor,
                spectrumAnalyzer: analyzer,
                fftSize: configuration.fftSize
            )
        }
    }

    public func updateDSPConfiguration(_ configuration: DSPConfiguration) {
        configLock.lock()
        currentDSPConfiguration = configuration
        configLock.unlock()
    }

    func makeSpectralProcessor(
        sampleRate: Double = StereoSTFTPipeline.defaultSampleRate
    ) -> (any StereoSpectralProcessor)? {
        spectralProcessorFactory(dspConfiguration, sampleRate)
    }

    public func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
        let activeDSPConfig = dspConfiguration

        // Query default output device first (also ensures a HAL client connection exists for self-PID lookup).
        let baseOutputDevice = try CoreAudioHAL.defaultOutputDevice()
        guard CoreAudioHAL.isDeviceAlive(baseOutputDevice.id) else {
            throw AudioCaptureError.outputDeviceUnavailable(name: baseOutputDevice.name)
        }
        let outputDeviceInputBufferCount = CoreAudioHAL.streamConfigurationChannelCounts(
            for: baseOutputDevice.id,
            scope: kAudioDevicePropertyScopeInput
        ).count

        // Build and create the Process Tap.
        let tapDescription = try makeTapDescription(for: source)
        var tapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDescription, &tapID)
        guard tapStatus == noErr, tapID != kAudioObjectUnknown else {
            if AudioCaptureError.isPermissionStatus(tapStatus) {
                throw AudioCaptureError.permissionDenied(status: tapStatus)
            }
            throw AudioCaptureError.tapCreationFailed(status: tapStatus)
        }

        // Track resources so any subsequent failure cleans up everything in reverse order.
        var aggregateDeviceID = AudioDeviceID(kAudioObjectUnknown)
        var ioProcID: AudioDeviceIOProcID?
        var renderContext: UnsafeMutablePointer<PassthroughRenderContext>?
        let latencySnapshotBox = AtomicLatencySnapshotBox()
        var didStartIO = false

        func rollback() {
            if didStartIO, let activeProcID = ioProcID, aggregateDeviceID != kAudioObjectUnknown {
                AudioDeviceStop(aggregateDeviceID, activeProcID)
            }
            if let activeProcID = ioProcID, aggregateDeviceID != kAudioObjectUnknown {
                AudioDeviceDestroyIOProcID(aggregateDeviceID, activeProcID)
            }
            if aggregateDeviceID != kAudioObjectUnknown {
                AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            }
            if tapID != kAudioObjectUnknown {
                AudioHardwareDestroyProcessTap(tapID)
            }
            if let context = renderContext {
                context.pointee.pipeline.release()
                context.pointee.scratch.release()
                context.deinitialize(count: 1)
                context.deallocate()
            }
        }

        do {
            let tapUID = try CoreAudioHAL.tapUID(for: tapID)
            let tapFormat = try CoreAudioHAL.tapFormat(for: tapID)

            let aggregateDescription = AggregateDeviceConfiguration.makeDescription(
                outputDeviceUID: baseOutputDevice.uid,
                tapUID: tapUID
            )
            let aggregateStatus = AudioHardwareCreateAggregateDevice(
                aggregateDescription as CFDictionary,
                &aggregateDeviceID
            )
            guard aggregateStatus == noErr, aggregateDeviceID != kAudioObjectUnknown else {
                throw AudioCaptureError.aggregateDeviceCreationFailed(status: aggregateStatus)
            }

            let outputFormat = try resolveOutputFormat(
                aggregateDeviceID: aggregateDeviceID,
                fallbackOutputDeviceID: baseOutputDevice.id
            )
            let resolvedTapFormat = resolveAggregateTapInputFormat(
                aggregateDeviceID: aggregateDeviceID,
                fallbackTapFormat: tapFormat
            )
            guard outputFormat.mSampleRate > 0 else {
                throw AudioCaptureError.unsupportedAudioFormat(
                    description: "Output device sample rate is invalid (\(outputFormat.mSampleRate))"
                )
            }
            guard resolvedTapFormat.mSampleRate > 0 else {
                throw AudioCaptureError.unsupportedAudioFormat(
                    description: "Tap input sample rate is invalid (\(resolvedTapFormat.mSampleRate))"
                )
            }

            let aggregateInputChannels = CoreAudioHAL.streamConfigurationChannelCounts(
                for: aggregateDeviceID,
                scope: kAudioDevicePropertyScopeInput
            )
            let layout = try PassthroughLayout.resolve(
                tapFormat: resolvedTapFormat,
                outputFormat: outputFormat,
                outputDeviceInputBufferCount: outputDeviceInputBufferCount,
                aggregateInputBufferChannelCounts: aggregateInputChannels
            )

            let resolvedSampleRate =
                outputFormat.mSampleRate > 0 ? outputFormat.mSampleRate : baseOutputDevice.sampleRate

            let halLatencyInfo = CoreAudioHAL.deviceLatencyInfo(
                for: aggregateDeviceID,
                fallbackSampleRate: resolvedSampleRate
            )

            let pipeline = try StereoSTFTPipeline(
                configuration: activeDSPConfig,
                sampleRate: resolvedSampleRate,
                spectralProcessor: spectralProcessorFactory(activeDSPConfig, resolvedSampleRate)
            )
            let scratch = StereoRenderScratch(capacity: max(4096, activeDSPConfig.fftSize * 2))

            let allocatedContext = UnsafeMutablePointer<PassthroughRenderContext>.allocate(capacity: 1)
            allocatedContext.initialize(
                to: PassthroughRenderContext(
                    layout: layout,
                    sampleRate: resolvedSampleRate,
                    pipeline: Unmanaged.passRetained(pipeline),
                    scratch: Unmanaged.passRetained(scratch),
                    latencySnapshot: latencySnapshotBox.pointer
                )
            )
            renderContext = allocatedContext

            var createdIOProcID: AudioDeviceIOProcID?
            let ioProcStatus = AudioDeviceCreateIOProcID(
                aggregateDeviceID,
                passthroughIOProc,
                allocatedContext,
                &createdIOProcID
            )
            guard ioProcStatus == noErr, let createdIOProcID else {
                throw AudioCaptureError.ioProcCreationFailed(status: ioProcStatus)
            }
            ioProcID = createdIOProcID

            let startStatus = AudioDeviceStart(aggregateDeviceID, createdIOProcID)
            guard startStatus == noErr else {
                throw AudioCaptureError.ioStartFailed(status: startStatus)
            }
            didStartIO = true

            let activeOutputDevice = AudioOutputDevice(
                id: baseOutputDevice.id,
                uid: baseOutputDevice.uid,
                name: baseOutputDevice.name,
                sampleRate: resolvedSampleRate,
                transportType: baseOutputDevice.transportType
            )

            return CoreAudioPassthroughSession(
                outputDevice: activeOutputDevice,
                dspConfiguration: activeDSPConfig,
                halLatencyInfo: halLatencyInfo,
                latencySnapshotBox: latencySnapshotBox,
                tapID: tapID,
                aggregateDeviceID: aggregateDeviceID,
                ioProcID: createdIOProcID,
                renderContext: allocatedContext
            )
        } catch {
            rollback()
            throw error
        }
    }

    private func makeTapDescription(for source: AudioCaptureSource) throws -> CATapDescription {
        let description: CATapDescription
        switch source {
        case .systemAudio:
            guard let selfProcessID = resolveSelfProcessObjectID() else {
                throw AudioCaptureError.selfProcessNotFound
            }
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: [selfProcessID])
        case .process(let process):
            guard CoreAudioHAL.processPID(for: process.id) != nil else {
                throw AudioCaptureError.processNotFound(process.id)
            }
            description = CATapDescription(stereoMixdownOfProcesses: [process.id])
        }

        description.name = "Phaslit Process Tap"
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        return description
    }

    private func resolveSelfProcessObjectID() -> AudioObjectID? {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        if let objectID = CoreAudioHAL.translatePIDToProcessObject(selfPID) {
            return objectID
        }
        // Fallback: scan HAL process list in case PID translation hasn't cached yet.
        guard let objectIDs = try? CoreAudioHAL.processObjectList() else {
            return nil
        }
        for objectID in objectIDs where CoreAudioHAL.processPID(for: objectID) == selfPID {
            return objectID
        }
        return nil
    }

    private func resolveOutputFormat(
        aggregateDeviceID: AudioDeviceID,
        fallbackOutputDeviceID: AudioDeviceID
    ) throws -> AudioStreamBasicDescription {
        let aggregateOutputStreams = CoreAudioHAL.streamIDs(
            for: aggregateDeviceID,
            scope: kAudioDevicePropertyScopeOutput
        )
        if let firstStream = aggregateOutputStreams.first,
            let format = try? CoreAudioHAL.streamVirtualFormat(for: firstStream)
        {
            return format
        }
        if let format = try? CoreAudioHAL.deviceStreamFormat(
            for: aggregateDeviceID,
            scope: kAudioDevicePropertyScopeOutput
        ) {
            return format
        }
        return try CoreAudioHAL.deviceStreamFormat(
            for: fallbackOutputDeviceID,
            scope: kAudioDevicePropertyScopeOutput
        )
    }

    private func resolveAggregateTapInputFormat(
        aggregateDeviceID: AudioDeviceID,
        fallbackTapFormat: AudioStreamBasicDescription
    ) -> AudioStreamBasicDescription {
        let aggregateInputStreams = CoreAudioHAL.streamIDs(
            for: aggregateDeviceID,
            scope: kAudioDevicePropertyScopeInput
        )
        if let tapStream = aggregateInputStreams.last,
            let streamFormat = try? CoreAudioHAL.streamVirtualFormat(for: tapStream)
        {
            return streamFormat
        }
        return fallbackTapFormat
    }
}

/// Owns live Core Audio handles for an active passthrough session and tears them down deterministically.
private final class CoreAudioPassthroughSession: AudioPassthroughSession, @unchecked Sendable {
    let outputDevice: AudioOutputDevice
    private let dspConfiguration: DSPConfiguration
    private let halLatencyInfo: CoreAudioDeviceLatencyInfo
    private let latencySnapshotBox: AtomicLatencySnapshotBox

    private let lock = NSLock()
    private var tapID: AudioObjectID
    private var aggregateDeviceID: AudioDeviceID
    private var ioProcID: AudioDeviceIOProcID?
    private var renderContext: UnsafeMutablePointer<PassthroughRenderContext>?
    private var isTornDown = false

    init(
        outputDevice: AudioOutputDevice,
        dspConfiguration: DSPConfiguration,
        halLatencyInfo: CoreAudioDeviceLatencyInfo,
        latencySnapshotBox: AtomicLatencySnapshotBox,
        tapID: AudioObjectID,
        aggregateDeviceID: AudioDeviceID,
        ioProcID: AudioDeviceIOProcID,
        renderContext: UnsafeMutablePointer<PassthroughRenderContext>
    ) {
        self.outputDevice = outputDevice
        self.dspConfiguration = dspConfiguration
        self.halLatencyInfo = halLatencyInfo
        self.latencySnapshotBox = latencySnapshotBox
        self.tapID = tapID
        self.aggregateDeviceID = aggregateDeviceID
        self.ioProcID = ioProcID
        self.renderContext = renderContext
    }

    var latencyMetrics: LiveCaptureLatencyMetrics? {
        lock.lock()
        let active = !isTornDown
        lock.unlock()
        guard active else {
            return nil
        }
        let measured = latencySnapshotBox.tryLoad()
        return AudioLatencyCalculator.liveCaptureMetrics(
            fftSize: dspConfiguration.fftSize,
            sampleRate: outputDevice.sampleRate,
            halInfo: halLatencyInfo,
            measuredSnapshot: measured
        )
    }

    deinit {
        teardown()
    }

    func teardown() {
        lock.lock()
        guard !isTornDown else {
            lock.unlock()
            return
        }
        isTornDown = true

        let procID = ioProcID
        let aggID = aggregateDeviceID
        let currentTapID = tapID
        let context = renderContext

        ioProcID = nil
        aggregateDeviceID = kAudioObjectUnknown
        tapID = kAudioObjectUnknown
        renderContext = nil
        lock.unlock()

        if let procID, aggID != kAudioObjectUnknown {
            // AudioDeviceStop waits until any in-flight IOProc invocation completes.
            AudioDeviceStop(aggID, procID)
            AudioDeviceDestroyIOProcID(aggID, procID)
        }

        if aggID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggID)
        }

        if currentTapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(currentTapID)
        }

        if let context {
            context.pointee.pipeline.release()
            context.pointee.scratch.release()
            context.deinitialize(count: 1)
            context.deallocate()
        }
    }
}
