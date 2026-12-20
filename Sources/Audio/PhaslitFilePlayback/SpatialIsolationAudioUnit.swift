import AVFAudio
import AudioToolbox
import CPhaslitAtomics
import Foundation
import PhaslitDSP

/// Heap-allocated atomic generation counter shared between non-real-time reset requesters and the audio thread.
///
/// The render context only stores the raw `pointer`; owners keep the box alive for as long as the pointer is in use.
final class AtomicGenerationBox: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<PhaslitAtomicGeneration>

    init() {
        pointer = UnsafeMutablePointer<PhaslitAtomicGeneration>.allocate(capacity: 1)
        phaslit_atomic_generation_init(pointer)
    }

    deinit {
        pointer.deallocate()
    }

    var currentGeneration: UInt64 {
        phaslit_atomic_generation_load(pointer)
    }

    @discardableResult
    func increment() -> UInt64 {
        phaslit_atomic_generation_increment(pointer)
    }
}

/// Requests a DSP pipeline reset or de-click ramp on the real-time thread of a `SpatialIsolationAudioUnit` without
/// taking locks.
///
/// Requests are picked up at the start of the next render cycle (for example after a seek, stop, loop wrap, or
/// time-pitch bypass transition).
package final class PipelineResetHandle: @unchecked Sendable {
    private let resetBox: AtomicGenerationBox
    private let declickBox: AtomicGenerationBox

    init(resetBox: AtomicGenerationBox, declickBox: AtomicGenerationBox = AtomicGenerationBox()) {
        self.resetBox = resetBox
        self.declickBox = declickBox
    }

    /// Signals the audio thread to clear STFT buffers and spectral processor state before its next render, followed by
    /// a short raised-cosine fade-in once the pipeline latency clears.
    package func requestReset() {
        resetBox.increment()
    }

    /// Signals the audio thread to apply a short raised-cosine dip ramp (fade-out then fade-in) to suppress clicks
    /// across live graph transitions such as toggling time-stretch bypass.
    package func requestDeclick() {
        declickBox.increment()
    }

    /// Number of reset requests issued so far.
    var requestedGeneration: UInt64 {
        resetBox.currentGeneration
    }

    /// Number of de-click requests issued so far.
    var requestedDeclickGeneration: UInt64 {
        declickBox.currentGeneration
    }
}

/// Pre-allocated state read by the render block through a single raw pointer.
struct DSPAudioUnitRenderContext {
    var isAllocated: Bool
    var isInterleaved: Bool
    var pipeline: Unmanaged<StereoSTFTPipeline>?
    var scratch: Unmanaged<StereoRenderScratch>?
    var fallbackBuffer: UnsafeMutablePointer<Float>?
    var fallbackCapacity: Int
    let resetGeneration: UnsafeMutablePointer<PhaslitAtomicGeneration>
    var observedResetGeneration: UInt64
    let declickGeneration: UnsafeMutablePointer<PhaslitAtomicGeneration>
    var observedDeclickGeneration: UInt64
    var fadeInDelayRemaining: Int
    var fadeInIndex: Int
    var fadeInLength: Int
    var dipIndex: Int
    var dipFadeOutLength: Int
    var dipFadeInLength: Int
    let playbackVolumeControl: UnsafePointer<PhaslitAtomicPlaybackVolume>?
    var playbackVolumeParameters: PlaybackVolumeParameters
    var playbackGainSmoother: PlaybackGainSmoother
}

/// In-process effect audio unit running `StereoSTFTPipeline` (and the spatial isolation processor) in `AVAudioEngine`.
///
/// Instantiate through `SpatialIsolationAudioUnit.makeEffectNode(dspConfiguration:spectralProcessorFactory:)`.
/// The render block captures only a raw context pointer and performs no allocation, locking, or ARC traffic.
package final class SpatialIsolationAudioUnit: AUAudioUnit {
    package static let componentDescription = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: fourCharCode("phsl"),
        componentManufacturer: fourCharCode("PHSL"),
        componentFlags: 0,
        componentFlagsMask: 0
    )

    private struct PendingConfiguration {
        let dspConfiguration: DSPConfiguration
        let spectralProcessorFactory: @Sendable (Double) -> (any StereoSpectralProcessor)?
        let resetBox: AtomicGenerationBox
        let declickBox: AtomicGenerationBox
        let playbackVolumeStore: PlaybackVolumeStore?
    }

    private static let factoryLock = NSLock()
    private static let pendingLock = NSLock()
    nonisolated(unsafe) private static var pendingConfiguration: PendingConfiguration?

    private static let registration: Void = {
        AUAudioUnit.registerSubclass(
            SpatialIsolationAudioUnit.self,
            as: componentDescription,
            name: "Phaslit: Spatial Isolation",
            version: 1
        )
    }()

    /// Creates an `AVAudioUnitEffect` hosting a new `SpatialIsolationAudioUnit` plus a handle that requests DSP resets.
    ///
    /// Safe to call from any thread. Configuration is handed to the audio unit through a lock-protected slot so the
    /// result is identical whether Core Audio instantiates the v3 unit directly or through `AUAudioUnitV2Bridge`.
    package static func makeEffectNode(
        dspConfiguration: DSPConfiguration,
        spectralProcessorFactory: @escaping @Sendable (Double) -> (any StereoSpectralProcessor)?,
        playbackVolumeStore: PlaybackVolumeStore? = nil
    ) -> (node: AVAudioUnitEffect, resetHandle: PipelineResetHandle) {
        _ = registration
        factoryLock.lock()
        defer { factoryLock.unlock() }

        let resetBox = AtomicGenerationBox()
        let declickBox = AtomicGenerationBox()
        pendingLock.lock()
        pendingConfiguration = PendingConfiguration(
            dspConfiguration: dspConfiguration,
            spectralProcessorFactory: spectralProcessorFactory,
            resetBox: resetBox,
            declickBox: declickBox,
            playbackVolumeStore: playbackVolumeStore
        )
        pendingLock.unlock()

        let node = AVAudioUnitEffect(audioComponentDescription: componentDescription)

        pendingLock.lock()
        pendingConfiguration = nil
        pendingLock.unlock()

        return (node, PipelineResetHandle(resetBox: resetBox, declickBox: declickBox))
    }

    private static func takePendingConfiguration() -> PendingConfiguration {
        pendingLock.lock()
        let pending = pendingConfiguration
        pendingLock.unlock()
        return pending
            ?? PendingConfiguration(
                dspConfiguration: DSPConfiguration(),
                spectralProcessorFactory: { _ in nil },
                resetBox: AtomicGenerationBox(),
                declickBox: AtomicGenerationBox(),
                playbackVolumeStore: nil
            )
    }

    private let dspConfiguration: DSPConfiguration
    private let spectralProcessorFactory: @Sendable (Double) -> (any StereoSpectralProcessor)?
    private let resetBox: AtomicGenerationBox
    private let declickBox: AtomicGenerationBox
    private let playbackVolumeStore: PlaybackVolumeStore?
    private let renderContext: UnsafeMutablePointer<DSPAudioUnitRenderContext>
    private let inputBus: AUAudioUnitBus
    private let outputBus: AUAudioUnitBus
    private lazy var inputBusArray = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [inputBus])
    private lazy var outputBusArray = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [outputBus])

    public override init(
        componentDescription: AudioComponentDescription,
        options: AudioComponentInstantiationOptions = []
    ) throws {
        let pending = Self.takePendingConfiguration()
        dspConfiguration = pending.dspConfiguration
        spectralProcessorFactory = pending.spectralProcessorFactory
        resetBox = pending.resetBox
        declickBox = pending.declickBox
        playbackVolumeStore = pending.playbackVolumeStore

        guard
            let defaultFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: StereoSTFTPipeline.defaultSampleRate,
                channels: 2,
                interleaved: false
            )
        else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
        }
        inputBus = try AUAudioUnitBus(format: defaultFormat)
        outputBus = try AUAudioUnitBus(format: defaultFormat)

        let initialVolume = pending.playbackVolumeStore?.load() ?? PlaybackVolumeParameters()
        renderContext = UnsafeMutablePointer<DSPAudioUnitRenderContext>.allocate(capacity: 1)
        renderContext.initialize(
            to: DSPAudioUnitRenderContext(
                isAllocated: false,
                isInterleaved: false,
                pipeline: nil,
                scratch: nil,
                fallbackBuffer: nil,
                fallbackCapacity: 0,
                resetGeneration: pending.resetBox.pointer,
                observedResetGeneration: 0,
                declickGeneration: pending.declickBox.pointer,
                observedDeclickGeneration: 0,
                fadeInDelayRemaining: 0,
                fadeInIndex: 0,
                fadeInLength: 0,
                dipIndex: 0,
                dipFadeOutLength: 0,
                dipFadeInLength: 0,
                playbackVolumeControl: pending.playbackVolumeStore.map { UnsafePointer($0.pointer) },
                playbackVolumeParameters: initialVolume,
                playbackGainSmoother: PlaybackGainSmoother(
                    initialGain: initialVolume.effectiveGain,
                    sampleRate: StereoSTFTPipeline.defaultSampleRate
                )
            )
        )

        try super.init(componentDescription: componentDescription, options: options)
        _ = inputBusArray
        _ = outputBusArray
        maximumFramesToRender = 4_096
    }

    deinit {
        Self.releaseResources(in: renderContext)
        renderContext.deinitialize(count: 1)
        renderContext.deallocate()
    }

    public override var inputBusses: AUAudioUnitBusArray {
        inputBusArray
    }

    public override var outputBusses: AUAudioUnitBusArray {
        outputBusArray
    }

    public override var canProcessInPlace: Bool {
        true
    }

    public override var latency: TimeInterval {
        let sampleRate = outputBusArray[0].format.sampleRate
        guard sampleRate > 0 else {
            return 0
        }
        return Double(dspConfiguration.fftSize) / sampleRate
    }

    public override func shouldChange(to format: AVAudioFormat, for bus: AUAudioUnitBus) -> Bool {
        Self.isSupported(format)
    }

    public override func allocateRenderResources() throws {
        let inputFormat = inputBusArray[0].format
        let outputFormat = outputBusArray[0].format
        guard Self.isSupported(outputFormat), Self.isSupported(inputFormat),
            inputFormat.sampleRate == outputFormat.sampleRate,
            inputFormat.isInterleaved == outputFormat.isInterleaved
        else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
        }

        try super.allocateRenderResources()

        Self.releaseResources(in: renderContext)

        let sampleRate = outputFormat.sampleRate
        let pipeline: StereoSTFTPipeline
        do {
            pipeline = try StereoSTFTPipeline(
                configuration: dspConfiguration,
                sampleRate: sampleRate,
                spectralProcessor: spectralProcessorFactory(sampleRate)
            )
        } catch {
            super.deallocateRenderResources()
            throw error
        }

        let maxFrames = Int(maximumFramesToRender)
        let scratch = StereoRenderScratch(capacity: max(4_096, max(maxFrames, dspConfiguration.fftSize * 2)))
        let fallbackCapacity = max(4_096, maxFrames)
        let fallback = UnsafeMutablePointer<Float>.allocate(capacity: fallbackCapacity * 2)
        fallback.initialize(repeating: 0, count: fallbackCapacity * 2)

        let fadeInLength = max(64, Int((sampleRate * 0.004).rounded()))
        let dipFadeOutLength = max(32, Int((sampleRate * 0.002).rounded()))
        let dipFadeInLength = fadeInLength

        renderContext.pointee.pipeline = Unmanaged.passRetained(pipeline)
        renderContext.pointee.scratch = Unmanaged.passRetained(scratch)
        renderContext.pointee.fallbackBuffer = fallback
        renderContext.pointee.fallbackCapacity = fallbackCapacity
        renderContext.pointee.isInterleaved = outputFormat.isInterleaved
        renderContext.pointee.observedResetGeneration = resetBox.currentGeneration
        renderContext.pointee.observedDeclickGeneration = declickBox.currentGeneration
        renderContext.pointee.fadeInDelayRemaining = 0
        renderContext.pointee.fadeInIndex = fadeInLength
        renderContext.pointee.fadeInLength = fadeInLength
        renderContext.pointee.dipIndex = dipFadeOutLength + dipFadeInLength
        renderContext.pointee.dipFadeOutLength = dipFadeOutLength
        renderContext.pointee.dipFadeInLength = dipFadeInLength
        let initialVolume = playbackVolumeStore?.load() ?? PlaybackVolumeParameters()
        renderContext.pointee.playbackVolumeParameters = initialVolume
        renderContext.pointee.playbackGainSmoother = PlaybackGainSmoother(
            initialGain: initialVolume.effectiveGain,
            sampleRate: sampleRate
        )
        renderContext.pointee.isAllocated = true
    }

    public override func deallocateRenderResources() {
        Self.releaseResources(in: renderContext)
        super.deallocateRenderResources()
    }

    public override var internalRenderBlock: AUInternalRenderBlock {
        let context = renderContext
        return { actionFlags, timestamp, frameCount, _, outputData, _, pullInputBlock in
            guard let pullInputBlock else {
                return kAudioUnitErr_NoConnection
            }
            return Self.render(
                context: context,
                actionFlags: actionFlags,
                timestamp: timestamp,
                frameCount: frameCount,
                outputData: outputData,
                pullInputBlock: pullInputBlock
            )
        }
    }

    // MARK: - Resources

    private static func isSupported(_ format: AVAudioFormat) -> Bool {
        format.commonFormat == .pcmFormatFloat32 && format.channelCount == 2 && format.sampleRate > 0
    }

    private static func releaseResources(in context: UnsafeMutablePointer<DSPAudioUnitRenderContext>) {
        context.pointee.isAllocated = false
        context.pointee.pipeline?.release()
        context.pointee.pipeline = nil
        context.pointee.scratch?.release()
        context.pointee.scratch = nil
        context.pointee.fallbackBuffer?.deallocate()
        context.pointee.fallbackBuffer = nil
        context.pointee.fallbackCapacity = 0
    }

    // MARK: - Real-Time Rendering

    private static func render(
        context: UnsafeMutablePointer<DSPAudioUnitRenderContext>,
        actionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timestamp: UnsafePointer<AudioTimeStamp>,
        frameCount: AUAudioFrameCount,
        outputData: UnsafeMutablePointer<AudioBufferList>,
        pullInputBlock: AURenderPullInputBlock
    ) -> AUAudioUnitStatus {
        guard context.pointee.isAllocated,
            let pipelineRef = context.pointee.pipeline,
            let scratchRef = context.pointee.scratch,
            let fallback = context.pointee.fallbackBuffer
        else {
            return kAudioUnitErr_Uninitialized
        }

        let frames = Int(frameCount)
        let isInterleaved = context.pointee.isInterleaved
        let channelsPerBuffer = isInterleaved ? 2 : 1
        let bytesPerBuffer = frames * channelsPerBuffer * MemoryLayout<Float>.size
        let buffers = UnsafeMutableAudioBufferListPointer(outputData)
        let expectedBufferCount = isInterleaved ? 1 : 2
        guard buffers.count >= expectedBufferCount else {
            return kAudioUnitErr_FormatNotSupported
        }

        if buffers[0].mData == nil || (!isInterleaved && buffers[1].mData == nil) {
            let capacity = context.pointee.fallbackCapacity
            guard frames <= capacity else {
                return kAudioUnitErr_TooManyFramesToProcess
            }
            if isInterleaved {
                buffers[0].mData = UnsafeMutableRawPointer(fallback)
                buffers[0].mDataByteSize = UInt32(bytesPerBuffer)
                buffers[0].mNumberChannels = 2
            } else {
                if buffers[0].mData == nil {
                    buffers[0].mData = UnsafeMutableRawPointer(fallback)
                    buffers[0].mDataByteSize = UInt32(bytesPerBuffer)
                    buffers[0].mNumberChannels = 1
                }
                if buffers[1].mData == nil {
                    buffers[1].mData = UnsafeMutableRawPointer(fallback.advanced(by: capacity))
                    buffers[1].mDataByteSize = UInt32(bytesPerBuffer)
                    buffers[1].mNumberChannels = 1
                }
            }
        }

        var pullFlags = AudioUnitRenderActionFlags()
        let pullStatus = pullInputBlock(&pullFlags, timestamp, frameCount, 0, outputData)
        guard pullStatus == noErr else {
            return pullStatus
        }

        // Pulled buffers may have been replaced by the upstream node; validate what is actually there.
        for index in 0..<expectedBufferCount {
            guard buffers[index].mData != nil, Int(buffers[index].mDataByteSize) >= bytesPerBuffer else {
                return kAudio_ParamError
            }
        }

        if pullFlags.contains(.unitRenderAction_OutputIsSilence) {
            for index in 0..<expectedBufferCount {
                if let data = buffers[index].mData {
                    memset(data, 0, bytesPerBuffer)
                }
            }
            actionFlags.pointee.remove(.unitRenderAction_OutputIsSilence)
        }

        let observedReset = phaslit_atomic_generation_load(context.pointee.resetGeneration)
        let observedDeclick = phaslit_atomic_generation_load(context.pointee.declickGeneration)
        pipelineRef._withUnsafeGuaranteedRef { pipeline in
            if observedReset != context.pointee.observedResetGeneration {
                pipeline.reset()
                context.pointee.observedResetGeneration = observedReset
                context.pointee.observedDeclickGeneration = observedDeclick
                context.pointee.fadeInDelayRemaining = pipeline.latencySamples
                context.pointee.fadeInIndex = 0
                context.pointee.dipIndex = context.pointee.dipFadeOutLength + context.pointee.dipFadeInLength
            } else if observedDeclick != context.pointee.observedDeclickGeneration {
                context.pointee.observedDeclickGeneration = observedDeclick
                context.pointee.dipIndex = 0
            }

            guard frames > 0 else {
                return
            }
            if isInterleaved {
                scratchRef._withUnsafeGuaranteedRef { scratch in
                    processInterleaved(
                        pipeline: pipeline,
                        scratch: scratch,
                        samples: buffers[0].mData,
                        frameCount: frames
                    )
                }
            } else if let left = buffers[0].mData, let right = buffers[1].mData {
                let leftSamples = left.assumingMemoryBound(to: Float.self)
                let rightSamples = right.assumingMemoryBound(to: Float.self)
                pipeline.process(
                    inputLeft: UnsafePointer(leftSamples),
                    inputRight: UnsafePointer(rightSamples),
                    outputLeft: leftSamples,
                    outputRight: rightSamples,
                    frameCount: frames
                )
            }
            applyDeclickIfNeeded(
                context: context,
                isInterleaved: isInterleaved,
                buffers: buffers,
                frameCount: frames
            )
            applyPlaybackVolumeIfNeeded(
                context: context,
                isInterleaved: isInterleaved,
                buffers: buffers,
                frameCount: frames
            )
        }
        return noErr
    }

    private static func applyPlaybackVolumeIfNeeded(
        context: UnsafeMutablePointer<DSPAudioUnitRenderContext>,
        isInterleaved: Bool,
        buffers: UnsafeMutableAudioBufferListPointer,
        frameCount: Int
    ) {
        guard let controlPointer = context.pointee.playbackVolumeControl else {
            return
        }
        if let latest = PlaybackVolumeStore.tryLoadRealtime(from: controlPointer) {
            context.pointee.playbackVolumeParameters = latest
        }
        let targetGain = context.pointee.playbackVolumeParameters.effectiveGain
        if isInterleaved {
            guard let raw = buffers[0].mData else {
                return
            }
            context.pointee.playbackGainSmoother.applyInterleavedStereo(
                samples: raw.assumingMemoryBound(to: Float.self),
                frameCount: frameCount,
                targetGain: targetGain
            )
        } else if let leftRaw = buffers[0].mData, let rightRaw = buffers[1].mData {
            context.pointee.playbackGainSmoother.applyPlanar(
                left: leftRaw.assumingMemoryBound(to: Float.self),
                right: rightRaw.assumingMemoryBound(to: Float.self),
                frameCount: frameCount,
                targetGain: targetGain
            )
        }
    }

    private static func applyDeclickIfNeeded(
        context: UnsafeMutablePointer<DSPAudioUnitRenderContext>,
        isInterleaved: Bool,
        buffers: UnsafeMutableAudioBufferListPointer,
        frameCount: Int
    ) {
        let fadeInLength = context.pointee.fadeInLength
        let dipFadeOutLength = context.pointee.dipFadeOutLength
        let dipFadeInLength = context.pointee.dipFadeInLength
        let dipTotalLength = dipFadeOutLength + dipFadeInLength

        let hasFadeIn = context.pointee.fadeInIndex < fadeInLength
        let hasDip = context.pointee.dipIndex < dipTotalLength
        guard hasFadeIn || hasDip else {
            return
        }

        if isInterleaved {
            guard let raw = buffers[0].mData else {
                return
            }
            let samples = raw.assumingMemoryBound(to: Float.self)
            for frame in 0..<frameCount {
                let gain = nextDeclickGain(
                    context: context,
                    fadeInLength: fadeInLength,
                    dipFadeOutLength: dipFadeOutLength,
                    dipFadeInLength: dipFadeInLength,
                    dipTotalLength: dipTotalLength
                )
                if gain < 1.0 {
                    samples[frame * 2] *= gain
                    samples[frame * 2 + 1] *= gain
                }
            }
        } else if let leftRaw = buffers[0].mData, let rightRaw = buffers[1].mData {
            let left = leftRaw.assumingMemoryBound(to: Float.self)
            let right = rightRaw.assumingMemoryBound(to: Float.self)
            for frame in 0..<frameCount {
                let gain = nextDeclickGain(
                    context: context,
                    fadeInLength: fadeInLength,
                    dipFadeOutLength: dipFadeOutLength,
                    dipFadeInLength: dipFadeInLength,
                    dipTotalLength: dipTotalLength
                )
                if gain < 1.0 {
                    left[frame] *= gain
                    right[frame] *= gain
                }
            }
        }
    }

    @inline(__always)
    private static func nextDeclickGain(
        context: UnsafeMutablePointer<DSPAudioUnitRenderContext>,
        fadeInLength: Int,
        dipFadeOutLength: Int,
        dipFadeInLength: Int,
        dipTotalLength: Int
    ) -> Float {
        var gain: Float = 1.0
        if context.pointee.fadeInIndex < fadeInLength {
            if context.pointee.fadeInDelayRemaining > 0 {
                context.pointee.fadeInDelayRemaining -= 1
            } else {
                let progress = (Float(context.pointee.fadeInIndex) + 0.5) / Float(fadeInLength)
                gain *= 0.5 * (1.0 - cos(Float.pi * progress))
                context.pointee.fadeInIndex += 1
            }
        }
        if context.pointee.dipIndex < dipTotalLength {
            let index = context.pointee.dipIndex
            if index < dipFadeOutLength {
                let progress = (Float(index) + 0.5) / Float(dipFadeOutLength)
                gain *= 0.5 * (1.0 + cos(Float.pi * progress))
            } else {
                let progress = (Float(index - dipFadeOutLength) + 0.5) / Float(dipFadeInLength)
                gain *= 0.5 * (1.0 - cos(Float.pi * progress))
            }
            context.pointee.dipIndex = index + 1
        }
        return gain
    }

    private static func processInterleaved(
        pipeline: StereoSTFTPipeline,
        scratch: StereoRenderScratch,
        samples: UnsafeMutableRawPointer?,
        frameCount: Int
    ) {
        guard let samples else {
            return
        }
        let data = samples.assumingMemoryBound(to: Float.self)
        var offset = 0
        while offset < frameCount {
            let chunk = min(frameCount - offset, scratch.capacity)
            let base = data.advanced(by: offset * 2)
            for index in 0..<chunk {
                scratch.inputLeft[index] = base[index * 2]
                scratch.inputRight[index] = base[index * 2 + 1]
            }
            pipeline.process(
                inputLeft: UnsafePointer(scratch.inputLeft),
                inputRight: UnsafePointer(scratch.inputRight),
                outputLeft: scratch.outputLeft,
                outputRight: scratch.outputRight,
                frameCount: chunk
            )
            for index in 0..<chunk {
                base[index * 2] = scratch.outputLeft[index]
                base[index * 2 + 1] = scratch.outputRight[index]
            }
            offset += chunk
        }
    }
}

private func fourCharCode(_ string: String) -> FourCharCode {
    string.utf8.reduce(FourCharCode(0)) { ($0 << 8) | FourCharCode($1) }
}
