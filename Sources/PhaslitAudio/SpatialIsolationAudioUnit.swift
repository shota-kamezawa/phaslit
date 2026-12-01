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

/// Requests a DSP pipeline reset on the real-time thread of a `SpatialIsolationAudioUnit` without taking locks.
///
/// The reset is applied at the start of the next render cycle (for example after a seek or stop).
public final class PipelineResetHandle: @unchecked Sendable {
    private let box: AtomicGenerationBox

    init(box: AtomicGenerationBox) {
        self.box = box
    }

    /// Signals the audio thread to clear STFT buffers and spectral processor state before its next render.
    public func requestReset() {
        box.increment()
    }

    /// Number of reset requests issued so far.
    var requestedGeneration: UInt64 {
        box.currentGeneration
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
}

/// In-process effect audio unit running `StereoSTFTPipeline` (and the spatial isolation processor) in `AVAudioEngine`.
///
/// Instantiate through `SpatialIsolationAudioUnit.makeEffectNode(dspConfiguration:spectralProcessorFactory:)`.
/// The render block captures only a raw context pointer and performs no allocation, locking, or ARC traffic.
public final class SpatialIsolationAudioUnit: AUAudioUnit {
    public static let componentDescription = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: fourCharCode("phsl"),
        componentManufacturer: fourCharCode("PHSL"),
        componentFlags: 0,
        componentFlagsMask: 0
    )

    private struct PendingConfiguration {
        let dspConfiguration: DSPConfiguration
        let spectralProcessorFactory: @Sendable (Double) -> (any StereoSpectralProcessor)?
        let generationBox: AtomicGenerationBox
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
    public static func makeEffectNode(
        dspConfiguration: DSPConfiguration,
        spectralProcessorFactory: @escaping @Sendable (Double) -> (any StereoSpectralProcessor)?
    ) -> (node: AVAudioUnitEffect, resetHandle: PipelineResetHandle) {
        _ = registration
        factoryLock.lock()
        defer { factoryLock.unlock() }

        let box = AtomicGenerationBox()
        pendingLock.lock()
        pendingConfiguration = PendingConfiguration(
            dspConfiguration: dspConfiguration,
            spectralProcessorFactory: spectralProcessorFactory,
            generationBox: box
        )
        pendingLock.unlock()

        let node = AVAudioUnitEffect(audioComponentDescription: componentDescription)

        pendingLock.lock()
        pendingConfiguration = nil
        pendingLock.unlock()

        return (node, PipelineResetHandle(box: box))
    }

    private static func takePendingConfiguration() -> PendingConfiguration {
        pendingLock.lock()
        let pending = pendingConfiguration
        pendingLock.unlock()
        return pending
            ?? PendingConfiguration(
                dspConfiguration: DSPConfiguration(),
                spectralProcessorFactory: { _ in nil },
                generationBox: AtomicGenerationBox()
            )
    }

    private let dspConfiguration: DSPConfiguration
    private let spectralProcessorFactory: @Sendable (Double) -> (any StereoSpectralProcessor)?
    private let generationBox: AtomicGenerationBox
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
        generationBox = pending.generationBox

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

        renderContext = UnsafeMutablePointer<DSPAudioUnitRenderContext>.allocate(capacity: 1)
        renderContext.initialize(
            to: DSPAudioUnitRenderContext(
                isAllocated: false,
                isInterleaved: false,
                pipeline: nil,
                scratch: nil,
                fallbackBuffer: nil,
                fallbackCapacity: 0,
                resetGeneration: pending.generationBox.pointer,
                observedResetGeneration: 0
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

        renderContext.pointee.pipeline = Unmanaged.passRetained(pipeline)
        renderContext.pointee.scratch = Unmanaged.passRetained(scratch)
        renderContext.pointee.fallbackBuffer = fallback
        renderContext.pointee.fallbackCapacity = fallbackCapacity
        renderContext.pointee.isInterleaved = outputFormat.isInterleaved
        renderContext.pointee.observedResetGeneration = generationBox.currentGeneration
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

        let observed = phaslit_atomic_generation_load(context.pointee.resetGeneration)
        pipelineRef._withUnsafeGuaranteedRef { pipeline in
            if observed != context.pointee.observedResetGeneration {
                pipeline.reset()
                context.pointee.observedResetGeneration = observed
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
        }
        return noErr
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
