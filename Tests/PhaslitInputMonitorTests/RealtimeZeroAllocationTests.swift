import CPhaslitAtomics
import CoreAudio
import Foundation
import PhaslitAllocationTracker
import PhaslitCoreAudioHAL
import Testing

@testable import PhaslitInputMonitor

private func allocateMonitorAudioBufferList(bufferCount: Int) -> UnsafeMutableRawPointer {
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

@Suite("InputMonitor Realtime Zero-Allocation Tests", .enabled(if: RealtimeAllocationTracker.isSupported))
struct InputMonitorRealtimeZeroAllocationTests {
    @Test(
        "InputMonitorBufferRouter.route performs zero allocations for mono and stereo across interleaved and planar layouts"
    )
    func bufferRouterZeroAllocations() {
        let sampleRate = 48_000.0
        let frameCount = 256

        let inInterleaved = UnsafeMutablePointer<Float>.allocate(capacity: frameCount * 2)
        let outInterleaved = UnsafeMutablePointer<Float>.allocate(capacity: frameCount * 2)
        let inPlanarL = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
        let inPlanarR = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
        let outPlanarL = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
        let outPlanarR = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
        let rawInI = allocateMonitorAudioBufferList(bufferCount: 1)
        let rawOutI = allocateMonitorAudioBufferList(bufferCount: 1)
        let rawInP = allocateMonitorAudioBufferList(bufferCount: 2)
        let rawOutP = allocateMonitorAudioBufferList(bufferCount: 2)
        defer {
            inInterleaved.deallocate()
            outInterleaved.deallocate()
            inPlanarL.deallocate()
            inPlanarR.deallocate()
            outPlanarL.deallocate()
            outPlanarR.deallocate()
            rawInI.deallocate()
            rawOutI.deallocate()
            rawInP.deallocate()
            rawOutP.deallocate()
        }

        var frame = 0
        while frame < frameCount {
            let leftSample: Float = frame == 0 ? 1.1 : 0.4
            let rightSample: Float = -0.25
            inInterleaved[frame * 2] = leftSample
            inInterleaved[frame * 2 + 1] = rightSample
            inPlanarL[frame] = leftSample
            inPlanarR[frame] = rightSample
            frame &+= 1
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
            mData: UnsafeMutableRawPointer(inPlanarL)
        )
        UnsafeMutableAudioBufferListPointer(inPPtr)[1] = AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize: byteSizeP,
            mData: UnsafeMutableRawPointer(inPlanarR)
        )
        UnsafeMutableAudioBufferListPointer(outPPtr)[0] = AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize: byteSizeP,
            mData: UnsafeMutableRawPointer(outPlanarL)
        )
        UnsafeMutableAudioBufferListPointer(outPPtr)[1] = AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize: byteSizeP,
            mData: UnsafeMutableRawPointer(outPlanarR)
        )

        let layoutI = InputMonitorLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelCount: 2,
            outputBufferOffset: 0,
            outputBufferCount: 1,
            outputIsNonInterleaved: false,
            outputChannelCount: 2
        )
        let layoutP = InputMonitorLayout(
            inputBufferOffset: 0,
            inputBufferCount: 2,
            inputIsNonInterleaved: true,
            inputChannelCount: 2,
            outputBufferOffset: 0,
            outputBufferCount: 2,
            outputIsNonInterleaved: true,
            outputChannelCount: 2
        )

        let monoParams = InputMonitorParameters(gain: 0.75, channelRouting: .ch1Mono, isMuted: false)
        let stereoParams = InputMonitorParameters(gain: 0.5, channelRouting: .ch1And2Stereo, isMuted: false)
        var smoother = InputMonitorGainSmoother(initialGain: 0.0, sampleRate: sampleRate)

        // Warm up once outside measurement.
        _ = InputMonitorBufferRouter.route(
            input: UnsafePointer(inIPtr),
            output: outIPtr,
            layout: layoutI,
            parameters: monoParams,
            gainSmoother: &smoother
        )

        var lastResult = InputMonitorRoutingResult.empty
        let metrics = RealtimeAllocationTracker.measure {
            var block = 0
            while block < 8 {
                _ = InputMonitorBufferRouter.route(
                    input: UnsafePointer(inIPtr),
                    output: outIPtr,
                    layout: layoutI,
                    parameters: monoParams,
                    gainSmoother: &smoother
                )
                lastResult = InputMonitorBufferRouter.route(
                    input: UnsafePointer(inPPtr),
                    output: outPPtr,
                    layout: layoutP,
                    parameters: stereoParams,
                    gainSmoother: &smoother
                )
                block &+= 1
            }
        }

        #expect(metrics.allocations == 0)
        #expect(metrics.deallocations == 0)
        #expect(metrics.allocatedBytes == 0)
        #expect(lastResult.routedFrames == frameCount)
        #expect(abs(lastResult.levelSnapshot.leftPeak - 1.1) < 1e-5)
        #expect(abs(lastResult.levelSnapshot.rightPeak - 0.25) < 1e-5)
        #expect(lastResult.levelSnapshot.isClipping)
    }

    @Test("inputMonitorIOProc performs zero allocations across steady state and lock-free control updates")
    func ioProcZeroAllocations() throws {
        let sampleRate = 48_000.0
        let frameCount = 128

        let controlStore = InputMonitorControlStore(
            initial: InputMonitorParameters(gain: 1.0, channelRouting: .ch1Mono, isMuted: false)
        )
        let levelBox = InputMonitorLevelBox()
        let latencyBox = AtomicLatencySnapshotBox()

        let layout = InputMonitorLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelCount: 2,
            outputBufferOffset: 0,
            outputBufferCount: 1,
            outputIsNonInterleaved: false,
            outputChannelCount: 2
        )

        let context = UnsafeMutablePointer<InputMonitorRenderContext>.allocate(capacity: 1)
        context.initialize(
            to: InputMonitorRenderContext(
                layout: layout,
                sampleRate: sampleRate,
                controlPointer: UnsafePointer(controlStore.pointer),
                levelPointer: levelBox.pointer,
                latencyPointer: latencyBox.pointer,
                cachedParameters: controlStore.load(),
                gainSmoother: InputMonitorGainSmoother(initialGain: 0.0, sampleRate: sampleRate)
            )
        )
        defer {
            context.deinitialize(count: 1)
            context.deallocate()
        }

        let inputSamples = UnsafeMutablePointer<Float>.allocate(capacity: frameCount * 2)
        let outputSamples = UnsafeMutablePointer<Float>.allocate(capacity: frameCount * 2)
        let rawIn = allocateMonitorAudioBufferList(bufferCount: 1)
        let rawOut = allocateMonitorAudioBufferList(bufferCount: 1)
        defer {
            inputSamples.deallocate()
            outputSamples.deallocate()
            rawIn.deallocate()
            rawOut.deallocate()
        }

        var frame = 0
        while frame < frameCount {
            inputSamples[frame * 2] = 0.5
            inputSamples[frame * 2 + 1] = -0.25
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
        outTime.mSampleTime = 1_288

        // Warm up once outside measurement.
        let warmupStatus = inputMonitorIOProc(
            AudioObjectID(kAudioObjectUnknown),
            &now,
            UnsafePointer(inPtr),
            &inTime,
            outPtr,
            &outTime,
            context
        )
        #expect(warmupStatus == noErr)

        let steadyOutcome = RealtimeAllocationTracker.measureResult { () -> OSStatus in
            var lastStatus: OSStatus = noErr
            var block = 0
            while block < 16 {
                lastStatus = inputMonitorIOProc(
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

        // Publish a lock-free control update outside measure and verify pickup + smoothing allocate nothing.
        controlStore.store(InputMonitorParameters(gain: 0.5, channelRouting: .ch1And2Stereo, isMuted: false))
        let updateOutcome = RealtimeAllocationTracker.measureResult { () -> OSStatus in
            var lastStatus: OSStatus = noErr
            var block = 0
            while block < 16 {
                lastStatus = inputMonitorIOProc(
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
        #expect(updateOutcome.result == noErr)
        #expect(updateOutcome.metrics.allocations == 0)
        #expect(updateOutcome.metrics.deallocations == 0)
        #expect(updateOutcome.metrics.allocatedBytes == 0)

        let level = try #require(levelBox.tryLoad())
        #expect(abs(level.leftPeak - 0.5) < 1e-5)
        #expect(abs(level.rightPeak - 0.25) < 1e-5)
        let latency = try #require(latencyBox.tryLoad())
        #expect(latency.ioDeltaFrames == 288.0)
        #expect(latency.sampleRate == sampleRate)
    }
}
