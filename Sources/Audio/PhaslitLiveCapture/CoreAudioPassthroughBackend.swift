import CPhaslitAtomics
import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP

/// Real-time render context passed as `inClientData` to the Core Audio IOProc.
///
/// Holds pre-allocated, unmanaged references so the IO callback performs zero heap allocations,
/// zero locks, and zero Swift ARC traffic. Ownership is released strictly after `AudioDeviceStop`
/// completes in `CoreAudioPassthroughSession.teardown()` or setup rollback.
private struct PassthroughRenderContext {
    let layout: PassthroughLayout
    let sampleRate: Double
    let pipelineSlot: UnsafeMutablePointer<PhaslitAtomicPipelineSlot>
    var activePipeline: Unmanaged<StereoSTFTPipeline>
    var observedPipelineGeneration: UInt64
    var declickState: LivePipelineDeclickState
    let scratch: Unmanaged<StereoRenderScratch>
    let pitchShiftStage: Unmanaged<RealtimePitchShiftStage>
    let pitchShiftControl: UnsafePointer<PhaslitAtomicPitchShiftControl>
    let latencySnapshot: UnsafeMutablePointer<PhaslitAtomicLatencySnapshot>
}

/// C-compatible Core Audio IOProc callback executing on the real-time audio thread.
private let passthroughIOProc: AudioDeviceIOProc = {
    _, _, inInputData, inInputTime, outOutputData, inOutputTime, inClientData in
    guard let inClientData else {
        return noErr
    }
    let context = inClientData.assumingMemoryBound(to: PassthroughRenderContext.self)
    LivePipelineSwapBox.pollSwap(
        slot: context.pointee.pipelineSlot,
        activePipeline: &context.pointee.activePipeline,
        observedGeneration: &context.pointee.observedPipelineGeneration,
        declickState: &context.pointee.declickState
    )
    let layout = context.pointee.layout
    let activePipeline = context.pointee.activePipeline
    let scratch = context.pointee.scratch
    let pitchShiftStage = context.pointee.pitchShiftStage
    let pitchShiftControl = context.pointee.pitchShiftControl
    let routedFrames = withUnsafeMutablePointer(to: &context.pointee.declickState) { declickPointer in
        activePipeline._withUnsafeGuaranteedRef { pipeline in
            scratch._withUnsafeGuaranteedRef { scratchRef in
                pitchShiftStage._withUnsafeGuaranteedRef { pitchStageRef in
                    AudioBufferRouter.routeWithPipeline(
                        input: inInputData,
                        output: outOutputData,
                        layout: layout,
                        pipeline: pipeline,
                        scratch: scratchRef,
                        declickState: declickPointer,
                        pitchShiftStage: pitchStageRef,
                        pitchShiftControl: pitchShiftControl
                    )
                }
            }
        }
    }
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
package final class CoreAudioPassthroughBackend: AudioPassthroughBackend, @unchecked Sendable {
    private let configLock = NSLock()
    private var currentDSPConfiguration: DSPConfiguration
    private let spectralProcessorFactory: @Sendable (DSPConfiguration, Double) -> (any StereoSpectralProcessor)?
    package let pitchShiftControlStore: PitchShiftControlStore

    package var dspConfiguration: DSPConfiguration {
        configLock.lock()
        defer { configLock.unlock() }
        return currentDSPConfiguration
    }

    package var pitchTranspose: PitchTranspose {
        pitchShiftControlStore.transpose
    }

    package init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        spectralProcessor: (any StereoSpectralProcessor)? = nil,
        pitchShiftControlStore: PitchShiftControlStore = PitchShiftControlStore()
    ) {
        self.currentDSPConfiguration = dspConfiguration
        self.spectralProcessorFactory = { _, _ in spectralProcessor }
        self.pitchShiftControlStore = pitchShiftControlStore
    }

    /// Creates a backend that constructs a fresh `SpatialIsolationProcessor` bound to
    /// `parameterStore` and optional `spectrumBuffer` for each capture session.
    package init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        parameterStore: SpatialParameterStore,
        smoothingFactor: Float = SpatialIsolationProcessor.defaultSmoothingFactor,
        spectrumBuffer: SpatialSpectrumBuffer? = nil,
        pitchShiftControlStore: PitchShiftControlStore = PitchShiftControlStore()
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
        self.pitchShiftControlStore = pitchShiftControlStore
    }

    package func updateDSPConfiguration(_ configuration: DSPConfiguration) {
        configLock.lock()
        currentDSPConfiguration = configuration
        configLock.unlock()
    }

    package func setPitchTranspose(_ transpose: PitchTranspose) {
        pitchShiftControlStore.store(transpose)
    }

    func makeSpectralProcessor(
        sampleRate: Double = StereoSTFTPipeline.defaultSampleRate
    ) -> (any StereoSpectralProcessor)? {
        spectralProcessorFactory(dspConfiguration, sampleRate)
    }

    func makePitchShiftStage(
        sampleRate: Double,
        maxFrames: Int = RealtimePitchShiftStage.defaultMaxFrames
    ) throws -> RealtimePitchShiftStage {
        try RealtimePitchShiftStage(
            sampleRate: sampleRate,
            maxFrames: maxFrames,
            initialControl: pitchShiftControlStore.load()
        )
    }

    package func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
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
        var pipelineSwapBox: LivePipelineSwapBox?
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
            pipelineSwapBox?.releaseAllAfterAudioStopped()
            if let context = renderContext {
                context.pointee.scratch.release()
                context.pointee.pitchShiftStage.release()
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
            let createdPipelineSwapBox = LivePipelineSwapBox(initialPipeline: pipeline)
            pipelineSwapBox = createdPipelineSwapBox

            let scratch = StereoRenderScratch(capacity: max(4096, activeDSPConfig.fftSize * 2))
            let pitchShiftStage = try makePitchShiftStage(
                sampleRate: resolvedSampleRate,
                maxFrames: scratch.capacity
            )

            let allocatedContext = UnsafeMutablePointer<PassthroughRenderContext>.allocate(capacity: 1)
            allocatedContext.initialize(
                to: PassthroughRenderContext(
                    layout: layout,
                    sampleRate: resolvedSampleRate,
                    pipelineSlot: createdPipelineSwapBox.slotPointer,
                    activePipeline: createdPipelineSwapBox.initialUnmanagedPipeline,
                    observedPipelineGeneration: LivePipelineSwapBox.initialGeneration,
                    declickState: LivePipelineDeclickState(sampleRate: resolvedSampleRate),
                    scratch: Unmanaged.passRetained(scratch),
                    pitchShiftStage: Unmanaged.passRetained(pitchShiftStage),
                    pitchShiftControl: UnsafePointer(pitchShiftControlStore.pointer),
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
                pitchShiftControlStore: pitchShiftControlStore,
                pitchShiftConfiguredLatencySeconds: pitchShiftStage.configuredLatencySeconds,
                pipelineSwapBox: createdPipelineSwapBox,
                spectralProcessorFactory: spectralProcessorFactory,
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
    private let halLatencyInfo: CoreAudioDeviceLatencyInfo
    private let latencySnapshotBox: AtomicLatencySnapshotBox
    private let pitchShiftControlStore: PitchShiftControlStore
    private let pitchShiftConfiguredLatencySeconds: TimeInterval
    private let pipelineSwapBox: LivePipelineSwapBox
    private let spectralProcessorFactory: @Sendable (DSPConfiguration, Double) -> (any StereoSpectralProcessor)?

    private let lock = NSLock()
    private let dspUpdateLock = NSLock()
    private var currentDSPConfiguration: DSPConfiguration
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
        pitchShiftControlStore: PitchShiftControlStore,
        pitchShiftConfiguredLatencySeconds: TimeInterval,
        pipelineSwapBox: LivePipelineSwapBox,
        spectralProcessorFactory: @escaping @Sendable (DSPConfiguration, Double) -> (any StereoSpectralProcessor)?,
        tapID: AudioObjectID,
        aggregateDeviceID: AudioDeviceID,
        ioProcID: AudioDeviceIOProcID,
        renderContext: UnsafeMutablePointer<PassthroughRenderContext>
    ) {
        self.outputDevice = outputDevice
        self.currentDSPConfiguration = dspConfiguration
        self.halLatencyInfo = halLatencyInfo
        self.latencySnapshotBox = latencySnapshotBox
        self.pitchShiftControlStore = pitchShiftControlStore
        self.pitchShiftConfiguredLatencySeconds = pitchShiftConfiguredLatencySeconds
        self.pipelineSwapBox = pipelineSwapBox
        self.spectralProcessorFactory = spectralProcessorFactory
        self.tapID = tapID
        self.aggregateDeviceID = aggregateDeviceID
        self.ioProcID = ioProcID
        self.renderContext = renderContext
    }

    var latencyMetrics: LiveCaptureLatencyMetrics? {
        lock.lock()
        let active = !isTornDown
        let activeDSPConfiguration = currentDSPConfiguration
        lock.unlock()
        guard active else {
            return nil
        }
        pipelineSwapBox.reclaimRetired()
        let measured = latencySnapshotBox.tryLoad()
        let pitchSnapshot = pitchShiftControlStore.load()
        return AudioLatencyCalculator.liveCaptureMetrics(
            fftSize: activeDSPConfiguration.fftSize,
            sampleRate: outputDevice.sampleRate,
            halInfo: halLatencyInfo,
            measuredSnapshot: measured,
            pitchShiftLatencySeconds: pitchShiftConfiguredLatencySeconds,
            isPitchShiftActive: !pitchSnapshot.isBypassed
        )
    }

    var pitchShiftLatencyInfo: LivePitchShiftLatencyInfo? {
        lock.lock()
        let active = !isTornDown
        lock.unlock()
        guard active else {
            return nil
        }
        let snapshot = pitchShiftControlStore.load()
        return LivePitchShiftLatencyInfo(
            isActive: !snapshot.isBypassed,
            configuredLatencySeconds: pitchShiftConfiguredLatencySeconds
        )
    }

    deinit {
        teardown()
    }

    func updateDSPConfiguration(_ configuration: DSPConfiguration) throws -> Bool {
        guard configuration.supportsPerfectReconstruction else {
            throw AudioCaptureError.unsupportedAudioFormat(
                description:
                    "Invalid DSP configuration (fftSize: \(configuration.fftSize), hopSize: \(configuration.hopSize))"
            )
        }

        dspUpdateLock.lock()
        defer { dspUpdateLock.unlock() }

        lock.lock()
        guard !isTornDown else {
            lock.unlock()
            return false
        }
        if currentDSPConfiguration == configuration {
            lock.unlock()
            return true
        }
        lock.unlock()

        let nextPipeline = try StereoSTFTPipeline(
            configuration: configuration,
            sampleRate: outputDevice.sampleRate,
            spectralProcessor: spectralProcessorFactory(configuration, outputDevice.sampleRate)
        )

        lock.lock()
        guard !isTornDown else {
            lock.unlock()
            return false
        }
        currentDSPConfiguration = configuration
        pipelineSwapBox.publish(nextPipeline)
        lock.unlock()
        return true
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

        pipelineSwapBox.releaseAllAfterAudioStopped()

        if let context {
            context.pointee.scratch.release()
            context.pointee.pitchShiftStage.release()
            context.deinitialize(count: 1)
            context.deallocate()
        }
    }
}
