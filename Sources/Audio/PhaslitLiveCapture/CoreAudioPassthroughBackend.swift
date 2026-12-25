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
internal struct PassthroughRenderContext {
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
    let handoffMuteFlag: UnsafePointer<PhaslitAtomicGeneration>
    let handoffMuteSilentFlag: UnsafeMutablePointer<PhaslitAtomicGeneration>
    var handoffMuteState: LiveHandoffMuteState
}

/// C-compatible Core Audio IOProc callback executing on the real-time audio thread.
internal let passthroughIOProc: AudioDeviceIOProc = {
    _, _, inInputData, inInputTime, outOutputData, inOutputTime, inClientData in
    guard let inClientData else {
        return noErr
    }
    let context = inClientData.assumingMemoryBound(to: PassthroughRenderContext.self)
    if phaslit_atomic_generation_load(context.pointee.handoffMuteFlag) != 0 {
        context.pointee.handoffMuteState.armMute()
    }
    if context.pointee.handoffMuteState.isFullySilent {
        AudioBufferRouter.zeroOutput(output: outOutputData)
        if phaslit_atomic_generation_load(context.pointee.handoffMuteSilentFlag) == 0 {
            phaslit_atomic_generation_increment(context.pointee.handoffMuteSilentFlag)
        }
        return noErr
    }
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
        withUnsafeMutablePointer(to: &context.pointee.handoffMuteState) { handoffMutePointer in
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
                            pitchShiftControl: pitchShiftControl,
                            handoffMuteState: handoffMutePointer
                        )
                    }
                }
            }
        }
    }
    if context.pointee.handoffMuteState.isFullySilent,
        phaslit_atomic_generation_load(context.pointee.handoffMuteSilentFlag) == 0
    {
        phaslit_atomic_generation_increment(context.pointee.handoffMuteSilentFlag)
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

/// Injectable control-thread Core Audio HAL operations for deterministic unit testing.
///
/// Used exclusively on non-real-time setup and teardown paths; the real-time IOProc
/// (`passthroughIOProc`) operates directly on pre-allocated unmanaged storage.
internal struct CoreAudioPassthroughHAL: Sendable {
    let outputDevices: @Sendable () throws -> [AudioOutputDevice]
    let defaultOutputDevice: @Sendable () throws -> AudioOutputDevice
    let isDeviceAlive: @Sendable (AudioDeviceID) -> Bool
    let streamConfigurationChannelCounts: @Sendable (AudioDeviceID, AudioObjectPropertyScope) -> [Int]
    let translatePIDToProcessObject: @Sendable (pid_t) -> AudioObjectID?
    let processObjectList: @Sendable () throws -> [AudioObjectID]
    let processPID: @Sendable (AudioObjectID) -> pid_t?
    let createProcessTap: @Sendable (CATapDescription) -> (OSStatus, AudioObjectID)
    let destroyProcessTap: @Sendable (AudioObjectID) -> OSStatus
    let tapUID: @Sendable (AudioObjectID) throws -> String
    let tapFormat: @Sendable (AudioObjectID) throws -> AudioStreamBasicDescription
    let createAggregateDevice: @Sendable (CFDictionary) -> (OSStatus, AudioDeviceID)
    let destroyAggregateDevice: @Sendable (AudioDeviceID) -> OSStatus
    let streamIDs: @Sendable (AudioDeviceID, AudioObjectPropertyScope) -> [AudioStreamID]
    let streamVirtualFormat: @Sendable (AudioStreamID) throws -> AudioStreamBasicDescription
    let deviceStreamFormat: @Sendable (AudioDeviceID, AudioObjectPropertyScope) throws -> AudioStreamBasicDescription
    let deviceLatencyInfo: @Sendable (AudioDeviceID, Double) -> CoreAudioDeviceLatencyInfo
    let createIOProcID:
        @Sendable (AudioDeviceID, AudioDeviceIOProc, UnsafeMutableRawPointer?) -> (OSStatus, AudioDeviceIOProcID?)
    let destroyIOProcID: @Sendable (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus
    let startDevice: @Sendable (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus
    let stopDevice: @Sendable (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus
    let currentDate: @Sendable () -> Date
    let sleepInterval: @Sendable (TimeInterval) -> Void

    init(
        outputDevices: @escaping @Sendable () throws -> [AudioOutputDevice],
        defaultOutputDevice: @escaping @Sendable () throws -> AudioOutputDevice,
        isDeviceAlive: @escaping @Sendable (AudioDeviceID) -> Bool,
        streamConfigurationChannelCounts: @escaping @Sendable (AudioDeviceID, AudioObjectPropertyScope) -> [Int],
        translatePIDToProcessObject: @escaping @Sendable (pid_t) -> AudioObjectID?,
        processObjectList: @escaping @Sendable () throws -> [AudioObjectID],
        processPID: @escaping @Sendable (AudioObjectID) -> pid_t?,
        createProcessTap: @escaping @Sendable (CATapDescription) -> (OSStatus, AudioObjectID),
        destroyProcessTap: @escaping @Sendable (AudioObjectID) -> OSStatus,
        tapUID: @escaping @Sendable (AudioObjectID) throws -> String,
        tapFormat: @escaping @Sendable (AudioObjectID) throws -> AudioStreamBasicDescription,
        createAggregateDevice: @escaping @Sendable (CFDictionary) -> (OSStatus, AudioDeviceID),
        destroyAggregateDevice: @escaping @Sendable (AudioDeviceID) -> OSStatus,
        streamIDs: @escaping @Sendable (AudioDeviceID, AudioObjectPropertyScope) -> [AudioStreamID],
        streamVirtualFormat: @escaping @Sendable (AudioStreamID) throws -> AudioStreamBasicDescription,
        deviceStreamFormat:
            @escaping @Sendable (AudioDeviceID, AudioObjectPropertyScope) throws -> AudioStreamBasicDescription,
        deviceLatencyInfo: @escaping @Sendable (AudioDeviceID, Double) -> CoreAudioDeviceLatencyInfo,
        createIOProcID:
            @escaping @Sendable (AudioDeviceID, AudioDeviceIOProc, UnsafeMutableRawPointer?) -> (
                OSStatus, AudioDeviceIOProcID?
            ),
        destroyIOProcID: @escaping @Sendable (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus,
        startDevice: @escaping @Sendable (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus,
        stopDevice: @escaping @Sendable (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus,
        currentDate: @escaping @Sendable () -> Date = { Date() },
        sleepInterval: @escaping @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) {
        self.outputDevices = outputDevices
        self.defaultOutputDevice = defaultOutputDevice
        self.isDeviceAlive = isDeviceAlive
        self.streamConfigurationChannelCounts = streamConfigurationChannelCounts
        self.translatePIDToProcessObject = translatePIDToProcessObject
        self.processObjectList = processObjectList
        self.processPID = processPID
        self.createProcessTap = createProcessTap
        self.destroyProcessTap = destroyProcessTap
        self.tapUID = tapUID
        self.tapFormat = tapFormat
        self.createAggregateDevice = createAggregateDevice
        self.destroyAggregateDevice = destroyAggregateDevice
        self.streamIDs = streamIDs
        self.streamVirtualFormat = streamVirtualFormat
        self.deviceStreamFormat = deviceStreamFormat
        self.deviceLatencyInfo = deviceLatencyInfo
        self.createIOProcID = createIOProcID
        self.destroyIOProcID = destroyIOProcID
        self.startDevice = startDevice
        self.stopDevice = stopDevice
        self.currentDate = currentDate
        self.sleepInterval = sleepInterval
    }

    static let live = CoreAudioPassthroughHAL(
        outputDevices: { try AudioOutputDeviceCatalog.fetchOutputDevices() },
        defaultOutputDevice: { try CoreAudioHAL.defaultOutputDevice() },
        isDeviceAlive: { CoreAudioHAL.isDeviceAlive($0) },
        streamConfigurationChannelCounts: { CoreAudioHAL.streamConfigurationChannelCounts(for: $0, scope: $1) },
        translatePIDToProcessObject: { CoreAudioHAL.translatePIDToProcessObject($0) },
        processObjectList: { try CoreAudioHAL.processObjectList() },
        processPID: { CoreAudioHAL.processPID(for: $0) },
        createProcessTap: { description in
            var tapID = AudioObjectID(kAudioObjectUnknown)
            let status = AudioHardwareCreateProcessTap(description, &tapID)
            return (status, tapID)
        },
        destroyProcessTap: { AudioHardwareDestroyProcessTap($0) },
        tapUID: { try CoreAudioHAL.tapUID(for: $0) },
        tapFormat: { try CoreAudioHAL.tapFormat(for: $0) },
        createAggregateDevice: { description in
            var aggregateID = AudioDeviceID(kAudioObjectUnknown)
            let status = AudioHardwareCreateAggregateDevice(description, &aggregateID)
            return (status, aggregateID)
        },
        destroyAggregateDevice: { AudioHardwareDestroyAggregateDevice($0) },
        streamIDs: { CoreAudioHAL.streamIDs(for: $0, scope: $1) },
        streamVirtualFormat: { try CoreAudioHAL.streamVirtualFormat(for: $0) },
        deviceStreamFormat: { try CoreAudioHAL.deviceStreamFormat(for: $0, scope: $1) },
        deviceLatencyInfo: { CoreAudioHAL.deviceLatencyInfo(for: $0, fallbackSampleRate: $1) },
        createIOProcID: { deviceID, ioProc, clientData in
            var procID: AudioDeviceIOProcID?
            let status = AudioDeviceCreateIOProcID(deviceID, ioProc, clientData, &procID)
            return (status, procID)
        },
        destroyIOProcID: { AudioDeviceDestroyIOProcID($0, $1) },
        startDevice: { AudioDeviceStart($0, $1) },
        stopDevice: { AudioDeviceStop($0, $1) }
    )
}

/// RAII wrapper owning a Core Audio Process Tap handle so it can be detached across Aggregate
/// Device rebuilds and is guaranteed to be destroyed exactly once on invalidation or deallocation.
internal final class CoreAudioProcessTap: ReusableProcessTap, @unchecked Sendable {
    private let lock = NSLock()
    private var tapID: AudioObjectID
    private let destroyTap: @Sendable (AudioObjectID) -> OSStatus

    init(
        tapID: AudioObjectID,
        destroyTap: @escaping @Sendable (AudioObjectID) -> OSStatus
    ) {
        self.tapID = tapID
        self.destroyTap = destroyTap
    }

    deinit {
        invalidate()
    }

    var activeTapID: AudioObjectID? {
        lock.lock()
        defer { lock.unlock() }
        return tapID == kAudioObjectUnknown ? nil : tapID
    }

    func invalidate() {
        lock.lock()
        let current = tapID
        tapID = kAudioObjectUnknown
        lock.unlock()

        if current != kAudioObjectUnknown {
            _ = destroyTap(current)
        }
    }
}

/// Live Core Audio Process Tap + Aggregate Device backend.
package final class CoreAudioPassthroughBackend: AudioPassthroughBackend, @unchecked Sendable {
    private let configLock = NSLock()
    private var currentDSPConfiguration: DSPConfiguration
    private let spectralProcessorFactory: @Sendable (DSPConfiguration, Double) -> (any StereoSpectralProcessor)?
    private let hal: CoreAudioPassthroughHAL
    package let pitchShiftControlStore: PitchShiftControlStore

    package var dspConfiguration: DSPConfiguration {
        configLock.lock()
        defer { configLock.unlock() }
        return currentDSPConfiguration
    }

    package var pitchTranspose: PitchTranspose {
        pitchShiftControlStore.transpose
    }

    package var isPitchTransposeEnabled: Bool {
        !pitchShiftControlStore.isBypassed
    }

    package convenience init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        spectralProcessor: (any StereoSpectralProcessor)? = nil,
        pitchShiftControlStore: PitchShiftControlStore = PitchShiftControlStore()
    ) {
        self.init(
            dspConfiguration: dspConfiguration,
            spectralProcessor: spectralProcessor,
            pitchShiftControlStore: pitchShiftControlStore,
            hal: .live
        )
    }

    internal init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        spectralProcessor: (any StereoSpectralProcessor)? = nil,
        pitchShiftControlStore: PitchShiftControlStore = PitchShiftControlStore(),
        hal: CoreAudioPassthroughHAL
    ) {
        self.currentDSPConfiguration = dspConfiguration
        self.spectralProcessorFactory = { _, _ in spectralProcessor }
        self.pitchShiftControlStore = pitchShiftControlStore
        self.hal = hal
    }

    /// Creates a backend that constructs a fresh `SpatialIsolationProcessor` bound to
    /// `parameterStore` and optional `spectrumBuffer` for each capture session.
    package convenience init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        parameterStore: SpatialParameterStore,
        smoothingFactor: Float = SpatialIsolationProcessor.defaultSmoothingFactor,
        spectrumBuffer: SpatialSpectrumBuffer? = nil,
        pitchShiftControlStore: PitchShiftControlStore = PitchShiftControlStore()
    ) {
        self.init(
            dspConfiguration: dspConfiguration,
            parameterStore: parameterStore,
            smoothingFactor: smoothingFactor,
            spectrumBuffer: spectrumBuffer,
            pitchShiftControlStore: pitchShiftControlStore,
            hal: .live
        )
    }

    internal init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        parameterStore: SpatialParameterStore,
        smoothingFactor: Float = SpatialIsolationProcessor.defaultSmoothingFactor,
        spectrumBuffer: SpatialSpectrumBuffer? = nil,
        pitchShiftControlStore: PitchShiftControlStore = PitchShiftControlStore(),
        hal: CoreAudioPassthroughHAL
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
        self.hal = hal
    }

    package func updateDSPConfiguration(_ configuration: DSPConfiguration) {
        configLock.lock()
        currentDSPConfiguration = configuration
        configLock.unlock()
    }

    package func setPitchTranspose(_ transpose: PitchTranspose) {
        pitchShiftControlStore.store(transpose)
    }

    package func setPitchTransposeEnabled(_ enabled: Bool) {
        pitchShiftControlStore.setBypassed(!enabled)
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
        try startSession(for: source, outputDeviceSelection: .systemDefault)
    }

    package func startSession(
        for source: AudioCaptureSource,
        outputDeviceSelection: AudioOutputDeviceSelection
    ) throws -> any AudioPassthroughSession {
        try startSession(for: source, outputDeviceSelection: outputDeviceSelection, reusingTap: nil)
    }

    package func startSession(
        for source: AudioCaptureSource,
        outputDeviceSelection: AudioOutputDeviceSelection,
        reusingTap reusableTap: (any ReusableProcessTap)?
    ) throws -> any AudioPassthroughSession {
        let activeDSPConfig = dspConfiguration

        // Resolve target output device first (also ensures a HAL client connection exists for self-PID lookup).
        let outputResolution = try resolveOutputDevice(for: outputDeviceSelection)
        let baseOutputDevice = outputResolution.device
        let outputDeviceInputBufferCount = hal.streamConfigurationChannelCounts(
            baseOutputDevice.id,
            kAudioDevicePropertyScopeInput
        ).count

        let prepared = try prepareTapAndAggregate(
            for: source,
            baseOutputDevice: baseOutputDevice,
            reusingTap: reusableTap
        )
        let ownedTap = prepared.ownedTap
        let tapWasReused = prepared.tapWasReused
        let aggregateDeviceID = prepared.aggregateDeviceID
        let tapFormat = prepared.tapFormat

        // Track resources so any subsequent failure cleans up everything in reverse order.
        var ioProcID: AudioDeviceIOProcID?
        var renderContext: UnsafeMutablePointer<PassthroughRenderContext>?
        var pipelineSwapBox: LivePipelineSwapBox?
        let latencySnapshotBox = AtomicLatencySnapshotBox()
        let handoffMuteFlag = AtomicHandoffMuteFlag()
        var didStartIO = false

        func rollback() {
            if didStartIO, let activeProcID = ioProcID, aggregateDeviceID != kAudioObjectUnknown {
                _ = hal.stopDevice(aggregateDeviceID, activeProcID)
            }
            if let activeProcID = ioProcID, aggregateDeviceID != kAudioObjectUnknown {
                _ = hal.destroyIOProcID(aggregateDeviceID, activeProcID)
            }
            if aggregateDeviceID != kAudioObjectUnknown {
                _ = hal.destroyAggregateDevice(aggregateDeviceID)
            }
            if !tapWasReused {
                ownedTap.invalidate()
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

            let aggregateInputChannels = hal.streamConfigurationChannelCounts(
                aggregateDeviceID,
                kAudioDevicePropertyScopeInput
            )
            let layout = try PassthroughLayout.resolve(
                tapFormat: resolvedTapFormat,
                outputFormat: outputFormat,
                outputDeviceInputBufferCount: outputDeviceInputBufferCount,
                aggregateInputBufferChannelCounts: aggregateInputChannels
            )

            let resolvedSampleRate =
                outputFormat.mSampleRate > 0 ? outputFormat.mSampleRate : baseOutputDevice.sampleRate

            let halLatencyInfo = hal.deviceLatencyInfo(aggregateDeviceID, resolvedSampleRate)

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

            var initialDeclickState = LivePipelineDeclickState(sampleRate: resolvedSampleRate)
            initialDeclickState.beginTransition(newPipelineLatencySamples: pipeline.latencySamples)

            let allocatedContext = UnsafeMutablePointer<PassthroughRenderContext>.allocate(capacity: 1)
            allocatedContext.initialize(
                to: PassthroughRenderContext(
                    layout: layout,
                    sampleRate: resolvedSampleRate,
                    pipelineSlot: createdPipelineSwapBox.slotPointer,
                    activePipeline: createdPipelineSwapBox.initialUnmanagedPipeline,
                    observedPipelineGeneration: LivePipelineSwapBox.initialGeneration,
                    declickState: initialDeclickState,
                    scratch: Unmanaged.passRetained(scratch),
                    pitchShiftStage: Unmanaged.passRetained(pitchShiftStage),
                    pitchShiftControl: UnsafePointer(pitchShiftControlStore.pointer),
                    latencySnapshot: latencySnapshotBox.pointer,
                    handoffMuteFlag: handoffMuteFlag.pointer,
                    handoffMuteSilentFlag: handoffMuteFlag.silentMutablePointer,
                    handoffMuteState: LiveHandoffMuteState(sampleRate: resolvedSampleRate)
                )
            )
            renderContext = allocatedContext

            let (ioProcStatus, createdIOProcID) = hal.createIOProcID(
                aggregateDeviceID,
                passthroughIOProc,
                allocatedContext
            )
            guard ioProcStatus == noErr, let createdIOProcID else {
                throw AudioCaptureError.ioProcCreationFailed(status: ioProcStatus)
            }
            ioProcID = createdIOProcID

            let startStatus = hal.startDevice(aggregateDeviceID, createdIOProcID)
            guard startStatus == noErr else {
                throw AudioCaptureError.ioStartFailed(status: startStatus)
            }
            didStartIO = true

            let activeOutputDevice = AudioOutputDevice(
                id: baseOutputDevice.id,
                uid: baseOutputDevice.uid,
                name: baseOutputDevice.name,
                outputChannelCount: baseOutputDevice.outputChannelCount,
                sampleRate: resolvedSampleRate,
                transportType: baseOutputDevice.transportType,
                isDefault: baseOutputDevice.isDefault
            )
            let resolvedOutput = AudioOutputDeviceResolution(
                device: activeOutputDevice,
                didFallbackToSystemDefault: outputResolution.didFallbackToSystemDefault,
                unavailableDeviceUID: outputResolution.unavailableDeviceUID
            )

            return CoreAudioPassthroughSession(
                outputDeviceResolution: resolvedOutput,
                dspConfiguration: activeDSPConfig,
                halLatencyInfo: halLatencyInfo,
                latencySnapshotBox: latencySnapshotBox,
                handoffMuteFlag: handoffMuteFlag,
                pitchShiftControlStore: pitchShiftControlStore,
                pitchShiftConfiguredLatencySeconds: pitchShiftStage.configuredLatencySeconds,
                pipelineSwapBox: createdPipelineSwapBox,
                spectralProcessorFactory: spectralProcessorFactory,
                ownedTap: ownedTap,
                aggregateDeviceID: aggregateDeviceID,
                ioProcID: createdIOProcID,
                renderContext: allocatedContext,
                hal: hal
            )
        } catch {
            rollback()
            throw error
        }
    }

    private func prepareTapAndAggregate(
        for source: AudioCaptureSource,
        baseOutputDevice: AudioOutputDevice,
        reusingTap reusableTap: (any ReusableProcessTap)?
    ) throws -> (
        ownedTap: CoreAudioProcessTap,
        tapWasReused: Bool,
        aggregateDeviceID: AudioDeviceID,
        tapFormat: AudioStreamBasicDescription
    ) {
        if let candidateTap = reusableTap as? CoreAudioProcessTap,
            let existingTapID = candidateTap.activeTapID
        {
            do {
                let (aggregateID, format) = try attachAggregateDevice(
                    tapID: existingTapID,
                    outputDeviceUID: baseOutputDevice.uid
                )
                return (
                    ownedTap: candidateTap,
                    tapWasReused: true,
                    aggregateDeviceID: aggregateID,
                    tapFormat: format
                )
            } catch {
                // If reusing the existing tap fails, destroy it and fall back to creating a fresh tap.
                candidateTap.invalidate()
            }
        } else {
            reusableTap?.invalidate()
        }

        let tapDescription = try makeTapDescription(for: source)
        let (tapStatus, tapID) = hal.createProcessTap(tapDescription)
        guard tapStatus == noErr, tapID != kAudioObjectUnknown else {
            if AudioCaptureError.isPermissionStatus(tapStatus) {
                throw AudioCaptureError.permissionDenied(status: tapStatus)
            }
            throw AudioCaptureError.tapCreationFailed(status: tapStatus)
        }

        let freshTap = CoreAudioProcessTap(tapID: tapID, destroyTap: hal.destroyProcessTap)
        do {
            let (aggregateID, format) = try attachAggregateDevice(
                tapID: tapID,
                outputDeviceUID: baseOutputDevice.uid
            )
            return (
                ownedTap: freshTap,
                tapWasReused: false,
                aggregateDeviceID: aggregateID,
                tapFormat: format
            )
        } catch {
            freshTap.invalidate()
            throw error
        }
    }

    private func attachAggregateDevice(
        tapID: AudioObjectID,
        outputDeviceUID: String
    ) throws -> (aggregateDeviceID: AudioDeviceID, tapFormat: AudioStreamBasicDescription) {
        let tapUID = try hal.tapUID(tapID)
        let tapFormat = try hal.tapFormat(tapID)
        let aggregateDescription = AggregateDeviceConfiguration.makeDescription(
            outputDeviceUID: outputDeviceUID,
            tapUID: tapUID
        )
        let (aggregateStatus, createdAggregateID) = hal.createAggregateDevice(
            aggregateDescription as CFDictionary
        )
        guard aggregateStatus == noErr, createdAggregateID != kAudioObjectUnknown else {
            if createdAggregateID != kAudioObjectUnknown {
                _ = hal.destroyAggregateDevice(createdAggregateID)
            }
            throw AudioCaptureError.aggregateDeviceCreationFailed(status: aggregateStatus)
        }
        return (aggregateDeviceID: createdAggregateID, tapFormat: tapFormat)
    }

    internal func resolveOutputDevice(
        for selection: AudioOutputDeviceSelection
    ) throws -> AudioOutputDeviceResolution {
        switch selection {
        case .systemDefault:
            let defaultDevice = try hal.defaultOutputDevice()
            guard hal.isDeviceAlive(defaultDevice.id) else {
                throw AudioCaptureError.outputDeviceUnavailable(name: defaultDevice.name)
            }
            return AudioOutputDeviceResolution(
                device: defaultDevice,
                didFallbackToSystemDefault: false,
                unavailableDeviceUID: nil
            )

        case .device(let rawUID):
            let trimmedUID = rawUID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedUID.isEmpty {
                let availableDevices = try hal.outputDevices()
                if let matched = availableDevices.first(where: { $0.uid == trimmedUID }),
                    hal.isDeviceAlive(matched.id)
                {
                    return AudioOutputDeviceResolution(
                        device: matched,
                        didFallbackToSystemDefault: false,
                        unavailableDeviceUID: nil
                    )
                }
            }
            let fallbackDefault = try hal.defaultOutputDevice()
            guard hal.isDeviceAlive(fallbackDefault.id) else {
                throw AudioCaptureError.outputDeviceUnavailable(name: fallbackDefault.name)
            }
            return AudioOutputDeviceResolution(
                device: fallbackDefault,
                didFallbackToSystemDefault: true,
                unavailableDeviceUID: trimmedUID.isEmpty ? nil : trimmedUID
            )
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
            guard hal.processPID(process.id) != nil else {
                throw AudioCaptureError.processNotFound(process.id)
            }
            description = CATapDescription(stereoMixdownOfProcesses: [process.id])
        }

        description.name = "Phaslit Process Tap"
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .muted
        return description
    }

    private func resolveSelfProcessObjectID() -> AudioObjectID? {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        if let objectID = hal.translatePIDToProcessObject(selfPID) {
            return objectID
        }
        // Fallback: scan HAL process list in case PID translation hasn't cached yet.
        guard let objectIDs = try? hal.processObjectList() else {
            return nil
        }
        for objectID in objectIDs where hal.processPID(objectID) == selfPID {
            return objectID
        }
        return nil
    }

    private func resolveOutputFormat(
        aggregateDeviceID: AudioDeviceID,
        fallbackOutputDeviceID: AudioDeviceID
    ) throws -> AudioStreamBasicDescription {
        let aggregateOutputStreams = hal.streamIDs(
            aggregateDeviceID,
            kAudioDevicePropertyScopeOutput
        )
        if let firstStream = aggregateOutputStreams.first,
            let format = try? hal.streamVirtualFormat(firstStream)
        {
            return format
        }
        if let format = try? hal.deviceStreamFormat(
            aggregateDeviceID,
            kAudioDevicePropertyScopeOutput
        ) {
            return format
        }
        return try hal.deviceStreamFormat(
            fallbackOutputDeviceID,
            kAudioDevicePropertyScopeOutput
        )
    }

    private func resolveAggregateTapInputFormat(
        aggregateDeviceID: AudioDeviceID,
        fallbackTapFormat: AudioStreamBasicDescription
    ) -> AudioStreamBasicDescription {
        let aggregateInputStreams = hal.streamIDs(
            aggregateDeviceID,
            kAudioDevicePropertyScopeInput
        )
        if let tapStream = aggregateInputStreams.last,
            let streamFormat = try? hal.streamVirtualFormat(tapStream)
        {
            return streamFormat
        }
        return fallbackTapFormat
    }
}

/// Owns live Core Audio handles for an active passthrough session and tears them down deterministically.
internal final class CoreAudioPassthroughSession: AudioPassthroughSession, @unchecked Sendable {
    static let handoffMutePollInterval: TimeInterval = 0.001

    let outputDeviceResolution: AudioOutputDeviceResolution
    var outputDevice: AudioOutputDevice { outputDeviceResolution.device }
    private let halLatencyInfo: CoreAudioDeviceLatencyInfo
    private let latencySnapshotBox: AtomicLatencySnapshotBox
    private let handoffMuteFlag: AtomicHandoffMuteFlag
    private let pitchShiftControlStore: PitchShiftControlStore
    private let pitchShiftConfiguredLatencySeconds: TimeInterval
    private let pipelineSwapBox: LivePipelineSwapBox
    private let spectralProcessorFactory: @Sendable (DSPConfiguration, Double) -> (any StereoSpectralProcessor)?
    private let hal: CoreAudioPassthroughHAL

    private let lock = NSLock()
    private let dspUpdateLock = NSLock()
    private var currentDSPConfiguration: DSPConfiguration
    private var ownedTap: CoreAudioProcessTap?
    private var aggregateDeviceID: AudioDeviceID
    private var ioProcID: AudioDeviceIOProcID?
    private var renderContext: UnsafeMutablePointer<PassthroughRenderContext>?
    private var isTornDown = false

    init(
        outputDeviceResolution: AudioOutputDeviceResolution,
        dspConfiguration: DSPConfiguration,
        halLatencyInfo: CoreAudioDeviceLatencyInfo,
        latencySnapshotBox: AtomicLatencySnapshotBox,
        handoffMuteFlag: AtomicHandoffMuteFlag,
        pitchShiftControlStore: PitchShiftControlStore,
        pitchShiftConfiguredLatencySeconds: TimeInterval,
        pipelineSwapBox: LivePipelineSwapBox,
        spectralProcessorFactory: @escaping @Sendable (DSPConfiguration, Double) -> (any StereoSpectralProcessor)?,
        ownedTap: CoreAudioProcessTap,
        aggregateDeviceID: AudioDeviceID,
        ioProcID: AudioDeviceIOProcID?,
        renderContext: UnsafeMutablePointer<PassthroughRenderContext>,
        hal: CoreAudioPassthroughHAL = .live
    ) {
        self.outputDeviceResolution = outputDeviceResolution
        self.currentDSPConfiguration = dspConfiguration
        self.halLatencyInfo = halLatencyInfo
        self.latencySnapshotBox = latencySnapshotBox
        self.handoffMuteFlag = handoffMuteFlag
        self.pitchShiftControlStore = pitchShiftControlStore
        self.pitchShiftConfiguredLatencySeconds = pitchShiftConfiguredLatencySeconds
        self.pipelineSwapBox = pipelineSwapBox
        self.spectralProcessorFactory = spectralProcessorFactory
        self.ownedTap = ownedTap
        self.aggregateDeviceID = aggregateDeviceID
        self.ioProcID = ioProcID
        self.renderContext = renderContext
        self.hal = hal
    }

    internal var activeOwnedTapID: AudioObjectID? {
        lock.lock()
        defer { lock.unlock() }
        return ownedTap?.activeTapID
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

    func beginMutedHandoff() {
        lock.lock()
        let active = !isTornDown
        lock.unlock()
        guard active else {
            return
        }
        handoffMuteFlag.arm()
    }

    func waitUntilMutedHandoffSilent(timeout: TimeInterval, shouldCancel: @Sendable () -> Bool) {
        let clampedTimeout = max(0, timeout)
        let deadline = hal.currentDate().addingTimeInterval(clampedTimeout)
        while true {
            if handoffMuteFlag.isSilent {
                return
            }
            lock.lock()
            let tornDown = isTornDown
            lock.unlock()
            if tornDown || shouldCancel() {
                return
            }
            let remaining = deadline.timeIntervalSince(hal.currentDate())
            if remaining <= 0 {
                return
            }
            hal.sleepInterval(min(Self.handoffMutePollInterval, remaining))
        }
    }

    func teardownAndDetachReusableTap() -> (any ReusableProcessTap)? {
        teardownInternal(detachTap: true)
    }

    func teardown() {
        _ = teardownInternal(detachTap: false)
    }

    private func teardownInternal(detachTap: Bool) -> CoreAudioProcessTap? {
        lock.lock()
        guard !isTornDown else {
            lock.unlock()
            return nil
        }
        isTornDown = true

        let procID = ioProcID
        let aggID = aggregateDeviceID
        let tap = ownedTap
        let context = renderContext

        ioProcID = nil
        aggregateDeviceID = kAudioObjectUnknown
        ownedTap = nil
        renderContext = nil
        lock.unlock()

        if let procID, aggID != kAudioObjectUnknown {
            // AudioDeviceStop waits until any in-flight IOProc invocation completes.
            _ = hal.stopDevice(aggID, procID)
            _ = hal.destroyIOProcID(aggID, procID)
        }

        if aggID != kAudioObjectUnknown {
            _ = hal.destroyAggregateDevice(aggID)
        }

        pipelineSwapBox.releaseAllAfterAudioStopped()

        if let context {
            context.pointee.scratch.release()
            context.pointee.pitchShiftStage.release()
            context.deinitialize(count: 1)
            context.deallocate()
        }

        if detachTap {
            return tap
        }
        tap?.invalidate()
        return nil
    }
}
