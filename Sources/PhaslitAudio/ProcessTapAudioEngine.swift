import CoreAudio
import Foundation
import PhaslitDSP

/// Active passthrough session handle owned by `ProcessTapAudioEngine`.
public protocol AudioPassthroughSession: AnyObject, Sendable {
    /// Output device currently receiving the passthrough audio.
    var outputDevice: AudioOutputDevice { get }
    /// Stops audio I/O and releases all underlying resources (IOProc, Aggregate Device, Process Tap).
    /// Must be safe to call multiple times (idempotent).
    func teardown()
}

/// Backend responsible for creating Core Audio Process Tap passthrough sessions.
public protocol AudioPassthroughBackend: Sendable {
    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession
}

/// Manages the lifecycle of Core Audio Process Tap passthrough playback.
///
/// Guarantees that at most one capture session is active at a time, and that any active tap and
/// aggregate device are reliably torn down on `stop()`, source switch, or `deinit`.
public final class ProcessTapAudioEngine: @unchecked Sendable {
    private let backend: any AudioPassthroughBackend
    private let lock = NSLock()
    private var activeSession: (any AudioPassthroughSession)?
    private var currentState: AudioEngineState = .stopped

    public init(backend: any AudioPassthroughBackend = CoreAudioPassthroughBackend()) {
        self.backend = backend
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
        smoothingFactor: Float = SpatialIsolationProcessor.defaultSmoothingFactor
    ) {
        self.init(
            backend: CoreAudioPassthroughBackend(
                dspConfiguration: dspConfiguration,
                parameterStore: parameterStore,
                smoothingFactor: smoothingFactor
            )
        )
    }

    deinit {
        stop()
    }

    /// Current engine state.
    public var state: AudioEngineState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    /// Starts audio passthrough for the specified source.
    ///
    /// If another session is already active, it is completely torn down before starting the new session.
    @discardableResult
    public func start(source: AudioCaptureSource) throws -> AudioOutputDevice {
        lock.lock()
        defer { lock.unlock() }

        teardownActiveSessionLocked()

        let session = try backend.startSession(for: source)
        activeSession = session
        currentState = .running(source: source, outputDevice: session.outputDevice)
        return session.outputDevice
    }

    /// Stops audio passthrough and restores original playback for any tapped processes.
    ///
    /// Safe to call repeatedly even when already stopped.
    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        teardownActiveSessionLocked()
    }

    private func teardownActiveSessionLocked() {
        if let session = activeSession {
            session.teardown()
            activeSession = nil
        }
        currentState = .stopped
    }
}

/// Real-time render context passed as `inClientData` to the Core Audio IOProc.
///
/// Holds pre-allocated, unmanaged references so the IO callback performs zero heap allocations,
/// zero locks, and zero Swift ARC traffic. Ownership is released strictly after `AudioDeviceStop`
/// completes in `CoreAudioPassthroughSession.teardown()` or setup rollback.
private struct PassthroughRenderContext {
    let layout: PassthroughLayout
    let pipeline: Unmanaged<StereoSTFTPipeline>
    let scratch: Unmanaged<StereoRenderScratch>
}

/// C-compatible Core Audio IOProc callback executing on the real-time audio thread.
private let passthroughIOProc: AudioDeviceIOProc = {
    _, _, inInputData, _, outOutputData, _, inClientData in
    guard let inClientData else {
        return noErr
    }
    let context = inClientData.assumingMemoryBound(to: PassthroughRenderContext.self)
    AudioBufferRouter.routeWithPipeline(
        input: inInputData,
        output: outOutputData,
        layout: context.pointee.layout,
        pipeline: context.pointee.pipeline.takeUnretainedValue(),
        scratch: context.pointee.scratch.takeUnretainedValue()
    )
    return noErr
}

/// Live Core Audio Process Tap + Aggregate Device backend.
public final class CoreAudioPassthroughBackend: AudioPassthroughBackend {
    public let dspConfiguration: DSPConfiguration
    private let spectralProcessorFactory: @Sendable () -> (any StereoSpectralProcessor)?

    public init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        spectralProcessor: (any StereoSpectralProcessor)? = nil
    ) {
        self.dspConfiguration = dspConfiguration
        self.spectralProcessorFactory = { spectralProcessor }
    }

    /// Creates a backend that constructs a fresh `SpatialIsolationProcessor` bound to
    /// `parameterStore` for each capture session.
    public init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        parameterStore: SpatialParameterStore,
        smoothingFactor: Float = SpatialIsolationProcessor.defaultSmoothingFactor
    ) {
        self.dspConfiguration = dspConfiguration
        self.spectralProcessorFactory = {
            SpatialIsolationProcessor(
                parameterStore: parameterStore,
                smoothingFactor: smoothingFactor
            )
        }
    }

    func makeSpectralProcessor() -> (any StereoSpectralProcessor)? {
        spectralProcessorFactory()
    }

    public func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
        // Query default output device first (also ensures a HAL client connection exists for self-PID lookup).
        let outputDevice = try CoreAudioHAL.defaultOutputDevice()
        let outputDeviceInputBufferCount = CoreAudioHAL.streamConfigurationChannelCounts(
            for: outputDevice.id,
            scope: kAudioDevicePropertyScopeInput
        ).count

        // Build and create the Process Tap.
        let tapDescription = try makeTapDescription(for: source)
        var tapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDescription, &tapID)
        guard tapStatus == noErr, tapID != kAudioObjectUnknown else {
            throw AudioCaptureError.tapCreationFailed(status: tapStatus)
        }

        // Track resources so any subsequent failure cleans up everything in reverse order.
        var aggregateDeviceID = AudioDeviceID(kAudioObjectUnknown)
        var ioProcID: AudioDeviceIOProcID?
        var renderContext: UnsafeMutablePointer<PassthroughRenderContext>?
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
                outputDeviceUID: outputDevice.uid,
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
                fallbackOutputDeviceID: outputDevice.id
            )
            let resolvedTapFormat = resolveAggregateTapInputFormat(
                aggregateDeviceID: aggregateDeviceID,
                fallbackTapFormat: tapFormat
            )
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

            let pipeline = try StereoSTFTPipeline(
                configuration: dspConfiguration,
                spectralProcessor: makeSpectralProcessor()
            )
            let scratch = StereoRenderScratch(capacity: max(4096, dspConfiguration.fftSize * 2))

            let allocatedContext = UnsafeMutablePointer<PassthroughRenderContext>.allocate(capacity: 1)
            allocatedContext.initialize(
                to: PassthroughRenderContext(
                    layout: layout,
                    pipeline: Unmanaged.passRetained(pipeline),
                    scratch: Unmanaged.passRetained(scratch)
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

            return CoreAudioPassthroughSession(
                outputDevice: outputDevice,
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

    private let lock = NSLock()
    private var tapID: AudioObjectID
    private var aggregateDeviceID: AudioDeviceID
    private var ioProcID: AudioDeviceIOProcID?
    private var renderContext: UnsafeMutablePointer<PassthroughRenderContext>?
    private var isTornDown = false

    init(
        outputDevice: AudioOutputDevice,
        tapID: AudioObjectID,
        aggregateDeviceID: AudioDeviceID,
        ioProcID: AudioDeviceIOProcID,
        renderContext: UnsafeMutablePointer<PassthroughRenderContext>
    ) {
        self.outputDevice = outputDevice
        self.tapID = tapID
        self.aggregateDeviceID = aggregateDeviceID
        self.ioProcID = ioProcID
        self.renderContext = renderContext
    }

    deinit {
        teardown()
    }

    func teardown() {
        lock.lock()
        defer { lock.unlock() }

        guard !isTornDown else {
            return
        }
        isTornDown = true

        if let activeProcID = ioProcID, aggregateDeviceID != kAudioObjectUnknown {
            // AudioDeviceStop waits until any in-flight IOProc invocation completes.
            AudioDeviceStop(aggregateDeviceID, activeProcID)
            AudioDeviceDestroyIOProcID(aggregateDeviceID, activeProcID)
            ioProcID = nil
        }

        if aggregateDeviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = kAudioObjectUnknown
        }

        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }

        if let context = renderContext {
            context.pointee.pipeline.release()
            context.pointee.scratch.release()
            context.deinitialize(count: 1)
            context.deallocate()
            renderContext = nil
        }
    }
}
