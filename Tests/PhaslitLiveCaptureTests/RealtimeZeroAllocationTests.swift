import CPhaslitAtomics
import CoreAudio
import Foundation
import PhaslitAllocationTracker
import PhaslitCoreAudioHAL
import PhaslitDSP
import Testing

@testable import PhaslitLiveCapture

private func allocateRawAudioBufferList(bufferCount: Int) -> UnsafeMutableRawPointer {
    let extraBuffers = max(0, bufferCount - 1)
    let byteCount = MemoryLayout<AudioBufferList>.size + extraBuffers * MemoryLayout<AudioBuffer>.stride
    let raw = UnsafeMutableRawPointer.allocate(
        byteCount: byteCount,
        alignment: MemoryLayout<AudioBufferList>.alignment
    )
    memset(raw, 0, byteCount)
    raw.assumingMemoryBound(to: AudioBufferList.self).pointee.mNumberBuffers = UInt32(bufferCount)
    return raw
}

@Suite("LiveCapture Realtime Zero-Allocation Tests", .enabled(if: RealtimeAllocationTracker.isSupported))
struct LiveCaptureRealtimeZeroAllocationTests {
    @Test("AudioBufferRouter.routeWithPipeline performs zero allocations with pitch shift, declick, and handoff mute")
    func routeWithPipelineZeroAllocations() throws {
        let sampleRate = 48_000.0
        let frameCount = 512

        let parameterStore = SpatialParameterStore(
            initial: SpatialParameters(pan: 0.0, width: 0.5, mode: .isolate, depth: 0.8)
        )
        let spectrumBuffer = SpatialSpectrumBuffer()
        spectrumBuffer.setConsumerActive(true)
        let analyzer = SpatialSpectrumAnalyzer(
            fftSize: DSPConfiguration.defaultFFTSize,
            sampleRate: sampleRate,
            buffer: spectrumBuffer
        )
        let processor = SpatialIsolationProcessor(
            parameterStore: parameterStore,
            smoothingFactor: SpatialIsolationProcessor.defaultSmoothingFactor,
            spectrumAnalyzer: analyzer,
            fftSize: DSPConfiguration.defaultFFTSize
        )
        let pipeline = try StereoSTFTPipeline(
            configuration: DSPConfiguration(),
            sampleRate: sampleRate,
            spectralProcessor: processor
        )
        let scratch = StereoRenderScratch(capacity: max(4_096, DSPConfiguration.defaultFFTSize * 2))
        let pitchControlStore = PitchShiftControlStore()
        pitchControlStore.store(PitchTranspose(semitones: 2))
        pitchControlStore.setBypassed(false)
        let pitchStage = try RealtimePitchShiftStage(
            sampleRate: sampleRate,
            maxFrames: scratch.capacity,
            initialControl: pitchControlStore.load()
        )
        var declickState = LivePipelineDeclickState(sampleRate: sampleRate)
        var handoffMuteState = LiveHandoffMuteState(sampleRate: sampleRate)

        let micInterleaved = UnsafeMutablePointer<Float>.allocate(capacity: frameCount * 2)
        let tapInterleaved = UnsafeMutablePointer<Float>.allocate(capacity: frameCount * 2)
        let outInterleaved = UnsafeMutablePointer<Float>.allocate(capacity: frameCount * 2)
        let inPlanarL = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
        let inPlanarR = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
        let outPlanarL = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
        let outPlanarR = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
        let rawInterleavedIn = allocateRawAudioBufferList(bufferCount: 2)
        let rawInterleavedOut = allocateRawAudioBufferList(bufferCount: 1)
        let rawPlanarIn = allocateRawAudioBufferList(bufferCount: 2)
        let rawPlanarOut = allocateRawAudioBufferList(bufferCount: 2)
        defer {
            micInterleaved.deallocate()
            tapInterleaved.deallocate()
            outInterleaved.deallocate()
            inPlanarL.deallocate()
            inPlanarR.deallocate()
            outPlanarL.deallocate()
            outPlanarR.deallocate()
            rawInterleavedIn.deallocate()
            rawInterleavedOut.deallocate()
            rawPlanarIn.deallocate()
            rawPlanarOut.deallocate()
        }

        let byteSizeInterleaved = UInt32(frameCount * 2 * MemoryLayout<Float>.size)
        let byteSizePlanar = UInt32(frameCount * MemoryLayout<Float>.size)

        var frame = 0
        while frame < frameCount {
            let t = Double(frame) / sampleRate
            let leftSample = Float(0.5 * sin(2.0 * Double.pi * 440.0 * t))
            let rightSample = Float(0.4 * sin(2.0 * Double.pi * 880.0 * t))
            micInterleaved[frame * 2] = 0.0
            micInterleaved[frame * 2 + 1] = 0.0
            tapInterleaved[frame * 2] = leftSample
            tapInterleaved[frame * 2 + 1] = rightSample
            inPlanarL[frame] = leftSample
            inPlanarR[frame] = rightSample
            frame &+= 1
        }

        let interleavedInPtr = rawInterleavedIn.assumingMemoryBound(to: AudioBufferList.self)
        let interleavedOutPtr = rawInterleavedOut.assumingMemoryBound(to: AudioBufferList.self)
        let interleavedInBuffers = UnsafeMutableAudioBufferListPointer(interleavedInPtr)
        interleavedInBuffers[0] = AudioBuffer(
            mNumberChannels: 2,
            mDataByteSize: byteSizeInterleaved,
            mData: UnsafeMutableRawPointer(micInterleaved)
        )
        interleavedInBuffers[1] = AudioBuffer(
            mNumberChannels: 2,
            mDataByteSize: byteSizeInterleaved,
            mData: UnsafeMutableRawPointer(tapInterleaved)
        )
        let interleavedOutBuffers = UnsafeMutableAudioBufferListPointer(interleavedOutPtr)
        interleavedOutBuffers[0] = AudioBuffer(
            mNumberChannels: 2,
            mDataByteSize: byteSizeInterleaved,
            mData: UnsafeMutableRawPointer(outInterleaved)
        )

        let planarInPtr = rawPlanarIn.assumingMemoryBound(to: AudioBufferList.self)
        let planarOutPtr = rawPlanarOut.assumingMemoryBound(to: AudioBufferList.self)
        let planarInBuffers = UnsafeMutableAudioBufferListPointer(planarInPtr)
        planarInBuffers[0] = AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize: byteSizePlanar,
            mData: UnsafeMutableRawPointer(inPlanarL)
        )
        planarInBuffers[1] = AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize: byteSizePlanar,
            mData: UnsafeMutableRawPointer(inPlanarR)
        )
        let planarOutBuffers = UnsafeMutableAudioBufferListPointer(planarOutPtr)
        planarOutBuffers[0] = AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize: byteSizePlanar,
            mData: UnsafeMutableRawPointer(outPlanarL)
        )
        planarOutBuffers[1] = AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize: byteSizePlanar,
            mData: UnsafeMutableRawPointer(outPlanarR)
        )

        let interleavedLayout = PassthroughLayout(
            inputBufferOffset: 1,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 2
        )
        let planarLayout = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 2,
            inputIsNonInterleaved: true,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: true,
            outputChannelsPerFrame: 2
        )

        let controlPtr = UnsafePointer(pitchControlStore.pointer)

        // Warm up STFT pipeline and NewTimePitch AU.
        var warmup = 0
        while warmup < 12 {
            withUnsafeMutablePointer(to: &declickState) { declickPtr in
                withUnsafeMutablePointer(to: &handoffMuteState) { mutePtr in
                    _ = AudioBufferRouter.routeWithPipeline(
                        input: UnsafePointer(interleavedInPtr),
                        output: interleavedOutPtr,
                        layout: interleavedLayout,
                        pipeline: pipeline,
                        scratch: scratch,
                        declickState: declickPtr,
                        pitchShiftStage: pitchStage,
                        pitchShiftControl: controlPtr,
                        handoffMuteState: mutePtr
                    )
                }
            }
            warmup &+= 1
        }

        // Steady-state interleaved (with non-zero inputBufferOffset) and planar routing.
        let steadyMetrics = RealtimeAllocationTracker.measure {
            var block = 0
            while block < 8 {
                withUnsafeMutablePointer(to: &declickState) { declickPtr in
                    withUnsafeMutablePointer(to: &handoffMuteState) { mutePtr in
                        _ = AudioBufferRouter.routeWithPipeline(
                            input: UnsafePointer(interleavedInPtr),
                            output: interleavedOutPtr,
                            layout: interleavedLayout,
                            pipeline: pipeline,
                            scratch: scratch,
                            declickState: declickPtr,
                            pitchShiftStage: pitchStage,
                            pitchShiftControl: controlPtr,
                            handoffMuteState: mutePtr
                        )
                    }
                }
                block &+= 1
            }

            var planarBlock = 0
            while planarBlock < 4 {
                withUnsafeMutablePointer(to: &declickState) { declickPtr in
                    withUnsafeMutablePointer(to: &handoffMuteState) { mutePtr in
                        _ = AudioBufferRouter.routeWithPipeline(
                            input: UnsafePointer(planarInPtr),
                            output: planarOutPtr,
                            layout: planarLayout,
                            pipeline: pipeline,
                            scratch: scratch,
                            declickState: declickPtr,
                            pitchShiftStage: pitchStage,
                            pitchShiftControl: controlPtr,
                            handoffMuteState: mutePtr
                        )
                    }
                }
                planarBlock &+= 1
            }
        }
        #expect(steadyMetrics.allocations == 0)
        #expect(steadyMetrics.deallocations == 0)
        #expect(steadyMetrics.allocatedBytes == 0)

        var maxBeforeMute: Float = 0.0
        var check = 0
        while check < frameCount {
            #expect(outPlanarL[check].isFinite)
            #expect(outPlanarR[check].isFinite)
            maxBeforeMute = max(maxBeforeMute, abs(outPlanarL[check]), abs(outPlanarR[check]))
            check &+= 1
        }
        #expect(maxBeforeMute > 0.0)

        // Transition: declick + pitch-shift bypass crossfade + handoff mute fade-out.
        pitchControlStore.setBypassed(true)
        declickState.beginTransition(newPipelineLatencySamples: pipeline.latencySamples)
        handoffMuteState.armMute()

        let transitionMetrics = RealtimeAllocationTracker.measure {
            var block = 0
            while block < 8 {
                withUnsafeMutablePointer(to: &declickState) { declickPtr in
                    withUnsafeMutablePointer(to: &handoffMuteState) { mutePtr in
                        _ = AudioBufferRouter.routeWithPipeline(
                            input: UnsafePointer(interleavedInPtr),
                            output: interleavedOutPtr,
                            layout: interleavedLayout,
                            pipeline: pipeline,
                            scratch: scratch,
                            declickState: declickPtr,
                            pitchShiftStage: pitchStage,
                            pitchShiftControl: controlPtr,
                            handoffMuteState: mutePtr
                        )
                    }
                }
                block &+= 1
            }
        }
        #expect(transitionMetrics.allocations == 0)
        #expect(transitionMetrics.deallocations == 0)
        #expect(transitionMetrics.allocatedBytes == 0)
        #expect(handoffMuteState.isFullySilent)

        var zeroCheck = 0
        while zeroCheck < frameCount * 2 {
            #expect(outInterleaved[zeroCheck] == 0.0)
            zeroCheck &+= 1
        }
    }

    @Test("passthroughIOProc performs zero allocations across steady state, pipeline swap, and handoff mute")
    func passthroughIOProcZeroAllocations() throws {
        let sampleRate = 48_000.0
        let frameCount = 512

        let initialPipeline = try StereoSTFTPipeline(
            configuration: DSPConfiguration(),
            sampleRate: sampleRate,
            spectralProcessor: SpatialIsolationProcessor(
                parameterStore: SpatialParameterStore(
                    initial: SpatialParameters(pan: 0.0, width: 0.5, mode: .isolate, depth: 0.7)),
                fftSize: DSPConfiguration.defaultFFTSize
            )
        )
        let replacementPipeline = try StereoSTFTPipeline(
            configuration: DSPConfiguration(fftSize: 1024, hopSize: 256),
            sampleRate: sampleRate,
            spectralProcessor: SpatialIsolationProcessor(
                parameterStore: SpatialParameterStore(
                    initial: SpatialParameters(pan: -0.3, width: 0.4, mode: .isolate, depth: 0.8)),
                fftSize: 1024
            )
        )
        let swapBox = LivePipelineSwapBox(initialPipeline: initialPipeline)
        let scratch = StereoRenderScratch(capacity: 4_096)
        let pitchControlStore = PitchShiftControlStore()
        pitchControlStore.store(PitchTranspose(semitones: 1))
        pitchControlStore.setBypassed(false)
        let pitchStage = try RealtimePitchShiftStage(
            sampleRate: sampleRate,
            maxFrames: scratch.capacity,
            initialControl: pitchControlStore.load()
        )
        let latencyBox = AtomicLatencySnapshotBox()
        let handoffMuteFlag = AtomicHandoffMuteFlag()

        let layout = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 2
        )

        let context = UnsafeMutablePointer<PassthroughRenderContext>.allocate(capacity: 1)
        context.initialize(
            to: PassthroughRenderContext(
                layout: layout,
                sampleRate: sampleRate,
                pipelineSlot: swapBox.slotPointer,
                activePipeline: swapBox.initialUnmanagedPipeline,
                observedPipelineGeneration: LivePipelineSwapBox.initialGeneration,
                declickState: LivePipelineDeclickState(sampleRate: sampleRate),
                scratch: Unmanaged.passRetained(scratch),
                pitchShiftStage: Unmanaged.passRetained(pitchStage),
                pitchShiftControl: UnsafePointer(pitchControlStore.pointer),
                latencySnapshot: latencyBox.pointer,
                handoffMuteFlag: handoffMuteFlag.pointer,
                handoffMuteSilentFlag: handoffMuteFlag.silentMutablePointer,
                handoffMuteState: LiveHandoffMuteState(sampleRate: sampleRate)
            )
        )
        defer {
            swapBox.releaseAllAfterAudioStopped()
            context.pointee.scratch.release()
            context.pointee.pitchShiftStage.release()
            context.deinitialize(count: 1)
            context.deallocate()
        }

        let inputSamples = UnsafeMutablePointer<Float>.allocate(capacity: frameCount * 2)
        let outputSamples = UnsafeMutablePointer<Float>.allocate(capacity: frameCount * 2)
        let rawIn = allocateRawAudioBufferList(bufferCount: 1)
        let rawOut = allocateRawAudioBufferList(bufferCount: 1)
        defer {
            inputSamples.deallocate()
            outputSamples.deallocate()
            rawIn.deallocate()
            rawOut.deallocate()
        }

        var frame = 0
        while frame < frameCount {
            let t = Double(frame) / sampleRate
            inputSamples[frame * 2] = Float(0.4 * sin(2.0 * Double.pi * 440.0 * t))
            inputSamples[frame * 2 + 1] = Float(0.4 * cos(2.0 * Double.pi * 440.0 * t))
            outputSamples[frame * 2] = 0.0
            outputSamples[frame * 2 + 1] = 0.0
            frame &+= 1
        }

        let byteSize = UInt32(frameCount * 2 * MemoryLayout<Float>.size)
        let inPtr = rawIn.assumingMemoryBound(to: AudioBufferList.self)
        let outPtr = rawOut.assumingMemoryBound(to: AudioBufferList.self)
        UnsafeMutableAudioBufferListPointer(inPtr)[0] = AudioBuffer(
            mNumberChannels: 2,
            mDataByteSize: byteSize,
            mData: UnsafeMutableRawPointer(inputSamples)
        )
        UnsafeMutableAudioBufferListPointer(outPtr)[0] = AudioBuffer(
            mNumberChannels: 2,
            mDataByteSize: byteSize,
            mData: UnsafeMutableRawPointer(outputSamples)
        )

        var now = AudioTimeStamp()
        var inTime = AudioTimeStamp()
        inTime.mFlags = .sampleTimeValid
        inTime.mSampleTime = 1_000
        var outTime = AudioTimeStamp()
        outTime.mFlags = .sampleTimeValid
        outTime.mSampleTime = 1_512

        // Warm up IOProc callbacks.
        var warmup = 0
        while warmup < 12 {
            let status = passthroughIOProc(
                AudioObjectID(kAudioObjectUnknown),
                &now,
                UnsafePointer(inPtr),
                &inTime,
                outPtr,
                &outTime,
                context
            )
            #expect(status == noErr)
            warmup &+= 1
        }

        // Steady-state callbacks.
        let steadyOutcome = RealtimeAllocationTracker.measureResult { () -> OSStatus in
            var lastStatus: OSStatus = noErr
            var block = 0
            while block < 8 {
                lastStatus = passthroughIOProc(
                    AudioObjectID(kAudioObjectUnknown),
                    &now,
                    UnsafePointer(inPtr),
                    &inTime,
                    outPtr,
                    &outTime,
                    context
                )
                block &+= 1
            }
            return lastStatus
        }
        #expect(steadyOutcome.result == noErr)
        #expect(steadyOutcome.metrics.allocations == 0)
        #expect(steadyOutcome.metrics.deallocations == 0)
        #expect(steadyOutcome.metrics.allocatedBytes == 0)

        // Publish replacement pipeline outside measure; adopt + declick inside measure.
        let publishedGeneration = swapBox.publish(replacementPipeline)
        let swapOutcome = RealtimeAllocationTracker.measureResult { () -> OSStatus in
            var lastStatus: OSStatus = noErr
            var block = 0
            while block < 8 {
                lastStatus = passthroughIOProc(
                    AudioObjectID(kAudioObjectUnknown),
                    &now,
                    UnsafePointer(inPtr),
                    &inTime,
                    outPtr,
                    &outTime,
                    context
                )
                block &+= 1
            }
            return lastStatus
        }
        #expect(swapOutcome.result == noErr)
        #expect(swapOutcome.metrics.allocations == 0)
        #expect(swapOutcome.metrics.deallocations == 0)
        #expect(swapOutcome.metrics.allocatedBytes == 0)
        #expect(swapBox.acknowledgedGeneration == publishedGeneration)

        // Arm handoff mute outside measure; render fade-out and fast-zero silent callbacks inside measure.
        handoffMuteFlag.arm()
        let muteOutcome = RealtimeAllocationTracker.measureResult { () -> OSStatus in
            var lastStatus: OSStatus = noErr
            var block = 0
            while block < 6 {
                lastStatus = passthroughIOProc(
                    AudioObjectID(kAudioObjectUnknown),
                    &now,
                    UnsafePointer(inPtr),
                    &inTime,
                    outPtr,
                    &outTime,
                    context
                )
                block &+= 1
            }
            return lastStatus
        }
        #expect(muteOutcome.result == noErr)
        #expect(muteOutcome.metrics.allocations == 0)
        #expect(muteOutcome.metrics.deallocations == 0)
        #expect(muteOutcome.metrics.allocatedBytes == 0)
        #expect(handoffMuteFlag.isSilent)

        let latency = try #require(latencyBox.tryLoad())
        #expect(latency.ioDeltaFrames == 512.0)
        #expect(latency.sampleRate == sampleRate)
    }

    @Test("AudioBufferRouter.routePassthrough performs zero allocations for interleaved and planar buffers")
    func routePassthroughZeroAllocations() {
        let frameCount = 256
        let inInterleaved = UnsafeMutablePointer<Float>.allocate(capacity: frameCount * 2)
        let outInterleaved = UnsafeMutablePointer<Float>.allocate(capacity: frameCount * 2)
        let inL = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
        let inR = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
        let outL = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
        let outR = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
        let rawInI = allocateRawAudioBufferList(bufferCount: 1)
        let rawOutI = allocateRawAudioBufferList(bufferCount: 1)
        let rawInP = allocateRawAudioBufferList(bufferCount: 2)
        let rawOutP = allocateRawAudioBufferList(bufferCount: 2)
        defer {
            inInterleaved.deallocate()
            outInterleaved.deallocate()
            inL.deallocate()
            inR.deallocate()
            outL.deallocate()
            outR.deallocate()
            rawInI.deallocate()
            rawOutI.deallocate()
            rawInP.deallocate()
            rawOutP.deallocate()
        }

        let byteSizeI = UInt32(frameCount * 2 * MemoryLayout<Float>.size)
        let byteSizeP = UInt32(frameCount * MemoryLayout<Float>.size)
        let inIPtr = rawInI.assumingMemoryBound(to: AudioBufferList.self)
        let outIPtr = rawOutI.assumingMemoryBound(to: AudioBufferList.self)
        let inPPtr = rawInP.assumingMemoryBound(to: AudioBufferList.self)
        let outPPtr = rawOutP.assumingMemoryBound(to: AudioBufferList.self)

        UnsafeMutableAudioBufferListPointer(inIPtr)[0] = AudioBuffer(
            mNumberChannels: 2,
            mDataByteSize: byteSizeI,
            mData: UnsafeMutableRawPointer(inInterleaved)
        )
        UnsafeMutableAudioBufferListPointer(outIPtr)[0] = AudioBuffer(
            mNumberChannels: 2,
            mDataByteSize: byteSizeI,
            mData: UnsafeMutableRawPointer(outInterleaved)
        )
        UnsafeMutableAudioBufferListPointer(inPPtr)[0] = AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize: byteSizeP,
            mData: UnsafeMutableRawPointer(inL)
        )
        UnsafeMutableAudioBufferListPointer(inPPtr)[1] = AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize: byteSizeP,
            mData: UnsafeMutableRawPointer(inR)
        )
        UnsafeMutableAudioBufferListPointer(outPPtr)[0] = AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize: byteSizeP,
            mData: UnsafeMutableRawPointer(outL)
        )
        UnsafeMutableAudioBufferListPointer(outPPtr)[1] = AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize: byteSizeP,
            mData: UnsafeMutableRawPointer(outR)
        )

        let layoutI = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 2
        )
        let layoutP = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 2,
            inputIsNonInterleaved: true,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: true,
            outputChannelsPerFrame: 2
        )

        let metrics = RealtimeAllocationTracker.measure {
            var block = 0
            while block < 16 {
                AudioBufferRouter.routePassthrough(
                    input: UnsafePointer(inIPtr),
                    output: outIPtr,
                    layout: layoutI
                )
                AudioBufferRouter.routePassthrough(
                    input: UnsafePointer(inPPtr),
                    output: outPPtr,
                    layout: layoutP
                )
                block &+= 1
            }
        }

        #expect(metrics.allocations == 0)
        #expect(metrics.deallocations == 0)
        #expect(metrics.allocatedBytes == 0)
    }
}
