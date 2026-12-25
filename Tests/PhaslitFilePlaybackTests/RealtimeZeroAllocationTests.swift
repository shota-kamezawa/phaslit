import AVFAudio
import AudioToolbox
import CoreAudio
import Foundation
import PhaslitAllocationTracker
import PhaslitDSP
import Testing

@testable import PhaslitFilePlayback

private func allocateAudioBufferListRaw(bufferCount: Int) -> UnsafeMutableRawPointer {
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

@Suite("FilePlayback Realtime Zero-Allocation Tests", .enabled(if: RealtimeAllocationTracker.isSupported))
struct FilePlaybackRealtimeZeroAllocationTests {
    @Test(
        "SpatialIsolationAudioUnit.internalRenderBlock performs zero allocations for planar steady state, reset, declick, and fallback buffers"
    )
    func nonInterleavedRenderBlockZeroAllocations() throws {
        let sampleRate = 48_000.0
        let frameCount = 512
        let parameterStore = SpatialParameterStore(
            initial: SpatialParameters(pan: 0.0, width: 0.6, mode: .isolate, depth: 0.8)
        )
        let spectrumBuffer = SpatialSpectrumBuffer()
        spectrumBuffer.setConsumerActive(true)

        let (node, resetHandle) = SpatialIsolationAudioUnit.makeEffectNode(
            dspConfiguration: DSPConfiguration(),
            spectralProcessorFactory: { rate in
                let analyzer = SpatialSpectrumAnalyzer(
                    fftSize: DSPConfiguration.defaultFFTSize,
                    sampleRate: rate,
                    buffer: spectrumBuffer
                )
                return SpatialIsolationProcessor(
                    parameterStore: parameterStore,
                    spectrumAnalyzer: analyzer,
                    fftSize: DSPConfiguration.defaultFFTSize
                )
            }
        )
        guard let audioUnit = node.auAudioUnit as? SpatialIsolationAudioUnit else {
            Issue.record("Expected SpatialIsolationAudioUnit subclass")
            return
        }

        try audioUnit.allocateRenderResources()
        defer { audioUnit.deallocateRenderResources() }

        let renderBlock = audioUnit.internalRenderBlock

        let sourceLeft = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
        let sourceRight = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
        let outLeft = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
        let outRight = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
        let rawList = allocateAudioBufferListRaw(bufferCount: 2)
        defer {
            sourceLeft.deallocate()
            sourceRight.deallocate()
            outLeft.deallocate()
            outRight.deallocate()
            rawList.deallocate()
        }

        var idx = 0
        while idx < frameCount {
            let t = Double(idx) / sampleRate
            sourceLeft[idx] = Float(0.5 * sin(2.0 * Double.pi * 440.0 * t))
            sourceRight[idx] = Float(0.5 * sin(2.0 * Double.pi * 880.0 * t))
            idx &+= 1
        }

        let bytesPerChannel = UInt32(frameCount * MemoryLayout<Float>.size)
        let listPtr = rawList.assumingMemoryBound(to: AudioBufferList.self)
        let bufferList = UnsafeMutableAudioBufferListPointer(listPtr)

        let srcLeftPtr = UnsafePointer(sourceLeft)
        let srcRightPtr = UnsafePointer(sourceRight)
        let copyByteCount = frameCount * MemoryLayout<Float>.size
        // Construct the ObjC pull block outside RealtimeAllocationTracker.measure.
        let pullInputBlock: AURenderPullInputBlock = { _, _, _, _, ioData in
            let ioBuffers = UnsafeMutableAudioBufferListPointer(ioData)
            if let dstL = ioBuffers[0].mData {
                memcpy(dstL, srcLeftPtr, copyByteCount)
            }
            if let dstR = ioBuffers[1].mData {
                memcpy(dstR, srcRightPtr, copyByteCount)
            }
            ioBuffers[0].mDataByteSize = bytesPerChannel
            ioBuffers[1].mDataByteSize = bytesPerChannel
            return noErr
        }

        var actionFlags = AudioUnitRenderActionFlags()
        var timestamp = AudioTimeStamp()
        timestamp.mFlags = .sampleTimeValid
        let renderFrames = AUAudioFrameCount(frameCount)

        func resetOutputPointers() {
            bufferList[0] = AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize: bytesPerChannel,
                mData: UnsafeMutableRawPointer(outLeft)
            )
            bufferList[1] = AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize: bytesPerChannel,
                mData: UnsafeMutableRawPointer(outRight)
            )
        }

        // Warm up STFT latency and caches.
        var warmup = 0
        while warmup < 8 {
            resetOutputPointers()
            let status = renderBlock(&actionFlags, &timestamp, renderFrames, 0, listPtr, nil, pullInputBlock)
            #expect(status == noErr)
            warmup &+= 1
        }

        // Steady-state planar rendering.
        let steadyOutcome = RealtimeAllocationTracker.measureResult { () -> OSStatus in
            var lastStatus: OSStatus = noErr
            var block = 0
            while block < 16 {
                resetOutputPointers()
                lastStatus = renderBlock(&actionFlags, &timestamp, renderFrames, 0, listPtr, nil, pullInputBlock)
                block &+= 1
            }
            return lastStatus
        }
        #expect(steadyOutcome.result == noErr)
        #expect(steadyOutcome.metrics.allocations == 0)
        #expect(steadyOutcome.metrics.deallocations == 0)
        #expect(steadyOutcome.metrics.allocatedBytes == 0)

        var maxAbs: Float = 0.0
        var check = 0
        while check < frameCount {
            #expect(outLeft[check].isFinite)
            #expect(outRight[check].isFinite)
            maxAbs = max(maxAbs, abs(outLeft[check]), abs(outRight[check]))
            check &+= 1
        }
        #expect(maxAbs > 0.0)

        // Reset + latency delay + raised-cosine fade-in.
        resetHandle.requestReset()
        let resetOutcome = RealtimeAllocationTracker.measureResult { () -> OSStatus in
            var lastStatus: OSStatus = noErr
            var block = 0
            while block < 8 {
                resetOutputPointers()
                lastStatus = renderBlock(&actionFlags, &timestamp, renderFrames, 0, listPtr, nil, pullInputBlock)
                block &+= 1
            }
            return lastStatus
        }
        #expect(resetOutcome.result == noErr)
        #expect(resetOutcome.metrics.allocations == 0)
        #expect(resetOutcome.metrics.deallocations == 0)
        #expect(resetOutcome.metrics.allocatedBytes == 0)

        // Declick dip ramp.
        resetHandle.requestDeclick()
        let declickOutcome = RealtimeAllocationTracker.measureResult { () -> OSStatus in
            var lastStatus: OSStatus = noErr
            var block = 0
            while block < 4 {
                resetOutputPointers()
                lastStatus = renderBlock(&actionFlags, &timestamp, renderFrames, 0, listPtr, nil, pullInputBlock)
                block &+= 1
            }
            return lastStatus
        }
        #expect(declickOutcome.result == noErr)
        #expect(declickOutcome.metrics.allocations == 0)
        #expect(declickOutcome.metrics.deallocations == 0)
        #expect(declickOutcome.metrics.allocatedBytes == 0)

        // Fallback buffer path (nil mData filled by AU's pre-allocated fallback buffer).
        let fallbackOutcome = RealtimeAllocationTracker.measureResult { () -> OSStatus in
            var lastStatus: OSStatus = noErr
            var block = 0
            while block < 4 {
                bufferList[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytesPerChannel, mData: nil)
                bufferList[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytesPerChannel, mData: nil)
                lastStatus = renderBlock(&actionFlags, &timestamp, renderFrames, 0, listPtr, nil, pullInputBlock)
                block &+= 1
            }
            return lastStatus
        }
        #expect(fallbackOutcome.result == noErr)
        #expect(fallbackOutcome.metrics.allocations == 0)
        #expect(fallbackOutcome.metrics.deallocations == 0)
        #expect(fallbackOutcome.metrics.allocatedBytes == 0)
    }

    @Test(
        "SpatialIsolationAudioUnit.internalRenderBlock performs zero allocations at 44.1 kHz and with silence pull flags"
    )
    func silenceFlagAndSampleRateChangeRenderBlockZeroAllocations() throws {
        let sampleRate = 44_100.0
        let frameCount = 512
        let parameterStore = SpatialParameterStore(
            initial: SpatialParameters(pan: -0.2, width: 0.5, mode: .isolate, depth: 0.8)
        )

        let (node, resetHandle) = SpatialIsolationAudioUnit.makeEffectNode(
            dspConfiguration: DSPConfiguration(),
            spectralProcessorFactory: { _ in
                SpatialIsolationProcessor(
                    parameterStore: parameterStore,
                    fftSize: DSPConfiguration.defaultFFTSize
                )
            }
        )
        guard let audioUnit = node.auAudioUnit as? SpatialIsolationAudioUnit else {
            Issue.record("Expected SpatialIsolationAudioUnit subclass")
            return
        }

        let format44k = try #require(
            AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 2,
                interleaved: false
            )
        )
        try audioUnit.inputBusses[0].setFormat(format44k)
        try audioUnit.outputBusses[0].setFormat(format44k)
        try audioUnit.allocateRenderResources()
        defer { audioUnit.deallocateRenderResources() }

        let renderBlock = audioUnit.internalRenderBlock

        let sourceLeft = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
        let sourceRight = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
        let outLeft = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
        let outRight = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
        let rawList = allocateAudioBufferListRaw(bufferCount: 2)
        defer {
            sourceLeft.deallocate()
            sourceRight.deallocate()
            outLeft.deallocate()
            outRight.deallocate()
            rawList.deallocate()
        }

        var idx = 0
        while idx < frameCount {
            let t = Double(idx) / sampleRate
            sourceLeft[idx] = Float(0.5 * sin(2.0 * Double.pi * 440.0 * t))
            sourceRight[idx] = Float(0.5 * cos(2.0 * Double.pi * 660.0 * t))
            idx &+= 1
        }

        let bytesPerChannel = UInt32(frameCount * MemoryLayout<Float>.size)
        let copyByteCount = frameCount * MemoryLayout<Float>.size
        let listPtr = rawList.assumingMemoryBound(to: AudioBufferList.self)
        let bufferList = UnsafeMutableAudioBufferListPointer(listPtr)

        let srcLeftPtr = UnsafePointer(sourceLeft)
        let srcRightPtr = UnsafePointer(sourceRight)
        let pullActiveBlock: AURenderPullInputBlock = { _, _, _, _, ioData in
            let ioBuffers = UnsafeMutableAudioBufferListPointer(ioData)
            if let dstL = ioBuffers[0].mData {
                memcpy(dstL, srcLeftPtr, copyByteCount)
            }
            if let dstR = ioBuffers[1].mData {
                memcpy(dstR, srcRightPtr, copyByteCount)
            }
            ioBuffers[0].mDataByteSize = bytesPerChannel
            ioBuffers[1].mDataByteSize = bytesPerChannel
            return noErr
        }
        let pullSilenceBlock: AURenderPullInputBlock = { pullFlags, _, _, _, ioData in
            let ioBuffers = UnsafeMutableAudioBufferListPointer(ioData)
            ioBuffers[0].mDataByteSize = bytesPerChannel
            ioBuffers[1].mDataByteSize = bytesPerChannel
            pullFlags.pointee.insert(.unitRenderAction_OutputIsSilence)
            return noErr
        }

        var actionFlags = AudioUnitRenderActionFlags()
        var timestamp = AudioTimeStamp()
        timestamp.mFlags = .sampleTimeValid
        let renderFrames = AUAudioFrameCount(frameCount)

        func resetOutputPointers() {
            bufferList[0] = AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize: bytesPerChannel,
                mData: UnsafeMutableRawPointer(outLeft)
            )
            bufferList[1] = AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize: bytesPerChannel,
                mData: UnsafeMutableRawPointer(outRight)
            )
        }

        // Warm up STFT latency and caches at 44.1 kHz.
        var warmup = 0
        while warmup < 8 {
            resetOutputPointers()
            let status = renderBlock(&actionFlags, &timestamp, renderFrames, 0, listPtr, nil, pullActiveBlock)
            #expect(status == noErr)
            warmup &+= 1
        }

        // Steady-state rendering at 44.1 kHz with declick dip.
        resetHandle.requestDeclick()
        let activeOutcome = RealtimeAllocationTracker.measureResult { () -> OSStatus in
            var lastStatus: OSStatus = noErr
            var block = 0
            while block < 8 {
                resetOutputPointers()
                lastStatus = renderBlock(&actionFlags, &timestamp, renderFrames, 0, listPtr, nil, pullActiveBlock)
                block &+= 1
            }
            return lastStatus
        }
        #expect(activeOutcome.result == noErr)
        #expect(activeOutcome.metrics.allocations == 0)
        #expect(activeOutcome.metrics.deallocations == 0)
        #expect(activeOutcome.metrics.allocatedBytes == 0)

        var maxAbs: Float = 0.0
        var check = 0
        while check < frameCount {
            #expect(outLeft[check].isFinite)
            #expect(outRight[check].isFinite)
            maxAbs = max(maxAbs, abs(outLeft[check]), abs(outRight[check]))
            check &+= 1
        }
        #expect(maxAbs > 0.0)

        // Upstream silence flag path clears OutputIsSilence and processes zeroed buffers without allocating.
        actionFlags.insert(.unitRenderAction_OutputIsSilence)
        let silenceOutcome = RealtimeAllocationTracker.measureResult { () -> OSStatus in
            var lastStatus: OSStatus = noErr
            var block = 0
            while block < 6 {
                resetOutputPointers()
                lastStatus = renderBlock(&actionFlags, &timestamp, renderFrames, 0, listPtr, nil, pullSilenceBlock)
                block &+= 1
            }
            return lastStatus
        }
        #expect(silenceOutcome.result == noErr)
        #expect(!actionFlags.contains(.unitRenderAction_OutputIsSilence))
        #expect(silenceOutcome.metrics.allocations == 0)
        #expect(silenceOutcome.metrics.deallocations == 0)
        #expect(silenceOutcome.metrics.allocatedBytes == 0)
    }
}
