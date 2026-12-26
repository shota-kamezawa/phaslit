import CPhaslitAtomics
import CoreAudio
import Foundation
import PhaslitConcurrencyTestSupport
import PhaslitCoreAudioHAL
import PhaslitDSP
import Testing

@testable import PhaslitLiveCapture

@Suite("LivePipelineSwap Tests")
struct LivePipelineSwapTests {
    @Test("C11 PhaslitAtomicPipelineSlot publishes, loads, and acknowledges generations accurately")
    func atomicPipelineSlotPrimitives() {
        let slot = UnsafeMutablePointer<PhaslitAtomicPipelineSlot>.allocate(capacity: 1)
        defer { slot.deallocate() }

        phaslit_atomic_pipeline_slot_init(slot, 0x1000, 1)
        #expect(phaslit_atomic_pipeline_slot_acknowledged_generation(slot) == 1)

        var pointer: UInt = 0
        var generation: UInt64 = 0
        #expect(phaslit_atomic_pipeline_slot_try_load(slot, &pointer, &generation))
        #expect(pointer == 0x1000)
        #expect(generation == 1)

        phaslit_atomic_pipeline_slot_publish(slot, 0x2000, 2)
        #expect(phaslit_atomic_pipeline_slot_acknowledged_generation(slot) == 1)
        #expect(phaslit_atomic_pipeline_slot_try_load(slot, &pointer, &generation))
        #expect(pointer == 0x2000)
        #expect(generation == 2)

        phaslit_atomic_pipeline_slot_acknowledge(slot, 2)
        #expect(phaslit_atomic_pipeline_slot_acknowledged_generation(slot) == 2)
    }

    @Test("LivePipelineSwapBox keeps retired pipelines alive until acknowledged and reclaims them deterministically")
    func retiredPipelineLifetimeAndReclamation() throws {
        weak var weakFirst: StereoSTFTPipeline?
        weak var weakSecond: StereoSTFTPipeline?
        weak var weakThird: StereoSTFTPipeline?

        let swapBox: LivePipelineSwapBox = try {
            let first = try StereoSTFTPipeline(configuration: .standard, sampleRate: 48_000)
            weakFirst = first
            return LivePipelineSwapBox(initialPipeline: first)
        }()

        var activePipeline = swapBox.initialUnmanagedPipeline
        var observedGeneration = LivePipelineSwapBox.initialGeneration
        var declick = LivePipelineDeclickState(sampleRate: 48_000)

        #expect(swapBox.currentGeneration == 1)
        #expect(swapBox.acknowledgedGeneration == 1)
        #expect(swapBox.retiredCount == 0)
        #expect(weakFirst != nil)

        // Publish rapid back-to-back updates before the audio thread polls.
        try {
            let second = try StereoSTFTPipeline(configuration: .lowLatency, sampleRate: 48_000)
            weakSecond = second
            let gen2 = swapBox.publish(second)
            #expect(gen2 == 2)

            let third = try StereoSTFTPipeline(configuration: .standard, sampleRate: 48_000)
            weakThird = third
            let gen3 = swapBox.publish(third)
            #expect(gen3 == 3)
        }()

        // Neither retired pipeline is released before the audio thread acknowledges gen 3.
        #expect(swapBox.retiredCount == 2)
        #expect(swapBox.reclaimRetired() == 0)
        #expect(weakFirst != nil)
        #expect(weakSecond != nil)
        #expect(weakThird != nil)

        // Audio thread adopts the latest pipeline (gen 3) in one wait-free poll.
        let swapped = LivePipelineSwapBox.pollSwap(
            slot: swapBox.slotPointer,
            activePipeline: &activePipeline,
            observedGeneration: &observedGeneration,
            declickState: &declick
        )
        #expect(swapped)
        #expect(observedGeneration == 3)
        #expect(swapBox.acknowledgedGeneration == 3)
        #expect(activePipeline._withUnsafeGuaranteedRef { $0.configuration == .standard })

        // Reclaiming releases both retired pipelines while keeping the active one alive.
        #expect(swapBox.reclaimRetired() == 2)
        #expect(swapBox.retiredCount == 0)
        #expect(weakFirst == nil)
        #expect(weakSecond == nil)
        #expect(weakThird != nil)

        // Repeated poll with no new publication is a no-op.
        let swappedAgain = LivePipelineSwapBox.pollSwap(
            slot: swapBox.slotPointer,
            activePipeline: &activePipeline,
            observedGeneration: &observedGeneration,
            declickState: &declick
        )
        #expect(!swappedAgain)

        // Teardown after audio stops releases the final active pipeline cleanly.
        swapBox.releaseAllAfterAudioStopped()
        #expect(weakThird == nil)
    }

    @Test("In-place FFT switch applies raised-cosine declick without leaking unprocessed center audio")
    func inPlaceSwitchDeclicksAndPreservesSpatialCut() throws {
        let sampleRate = 48_000.0
        let parameterStore = SpatialParameterStore(
            initial: SpatialParameters(
                pan: 0.0,
                width: 0.35,
                mode: .cut,
                depth: 1.0,
                monoMonitor: false,
                bypass: false
            )
        )
        func makePipeline(_ configuration: DSPConfiguration) throws -> StereoSTFTPipeline {
            try StereoSTFTPipeline(
                configuration: configuration,
                sampleRate: sampleRate,
                spectralProcessor: SpatialIsolationProcessor(
                    parameterStore: parameterStore,
                    fftSize: configuration.fftSize
                )
            )
        }

        let initialPipeline = try makePipeline(.standard)
        let swapBox = LivePipelineSwapBox(initialPipeline: initialPipeline)
        defer { swapBox.releaseAllAfterAudioStopped() }

        var activePipeline = swapBox.initialUnmanagedPipeline
        var observedGeneration = LivePipelineSwapBox.initialGeneration
        var declick = LivePipelineDeclickState(sampleRate: sampleRate)
        let scratch = StereoRenderScratch(capacity: 4096)

        let layout = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 2
        )

        // Feed a stereo signal containing a centered 440 Hz tone (to be cut) plus hard-left 1 kHz tone (to pass).
        let blockSize = 512
        let preSwitchBlocks = 16
        let postSwitchBlocks = 16
        let totalBlocks = preSwitchBlocks + postSwitchBlocks
        var renderedLeft: [Float] = []
        var renderedRight: [Float] = []
        renderedLeft.reserveCapacity(totalBlocks * blockSize)
        renderedRight.reserveCapacity(totalBlocks * blockSize)

        for blockIndex in 0..<totalBlocks {
            if blockIndex == preSwitchBlocks {
                let lowLatencyPipeline = try makePipeline(.lowLatency)
                swapBox.publish(lowLatencyPipeline)
            }

            LivePipelineSwapBox.pollSwap(
                slot: swapBox.slotPointer,
                activePipeline: &activePipeline,
                observedGeneration: &observedGeneration,
                declickState: &declick
            )

            var inputInterleaved = [Float](repeating: 0, count: blockSize * 2)
            for frame in 0..<blockSize {
                let sampleIndex = blockIndex * blockSize + frame
                let t = Double(sampleIndex) / sampleRate
                let centerTone = 0.5 * Float(sin(2.0 * Double.pi * 440.0 * t))
                let hardLeftTone = 0.4 * Float(sin(2.0 * Double.pi * 1_000.0 * t))
                inputInterleaved[frame * 2] = centerTone + hardLeftTone
                inputInterleaved[frame * 2 + 1] = centerTone
            }

            let outInit = [Float](repeating: 0, count: blockSize * 2)
            withInterleavedBuffers(input: inputInterleaved, output: outInit) { inputList, outputList, extract in
                _ = withUnsafeMutablePointer(to: &declick) { declickPtr in
                    activePipeline._withUnsafeGuaranteedRef { pipeline in
                        AudioBufferRouter.routeWithPipeline(
                            input: inputList,
                            output: outputList,
                            layout: layout,
                            pipeline: pipeline,
                            scratch: scratch,
                            declickState: declickPtr
                        )
                    }
                }
                let out = extract()
                for frame in 0..<blockSize {
                    renderedLeft.append(out[frame * 2])
                    renderedRight.append(out[frame * 2 + 1])
                }
            }
        }

        #expect(observedGeneration == 2)
        #expect(swapBox.acknowledgedGeneration == 2)
        #expect(swapBox.reclaimRetired() == 1)

        // The right channel only receives the centered 440 Hz tone (cut target). It must remain
        // strongly attenuated throughout the switch (no burst of raw unmuted audio).
        let switchSample = preSwitchBlocks * blockSize
        let preSwitchRightPeak =
            renderedRight[(switchSample - 512)..<switchSample]
            .map { abs($0) }
            .max() ?? 1.0
        let preLatencyRightPeak =
            renderedRight[switchSample..<(switchSample + 1024)]
            .map { abs($0) }
            .max() ?? 1.0
        let postLatencyRightPeak =
            renderedRight[(switchSample + 1024)..<(switchSample + 2048)]
            .map { abs($0) }
            .max() ?? 1.0
        #expect(preSwitchRightPeak < 0.08)
        #expect(preLatencyRightPeak < 0.08)
        #expect(postLatencyRightPeak < 0.08)

        // Around the swap boundary, the declick tail avoids a hard sample-to-sample step jump.
        let boundaryJumpLeft = abs(renderedLeft[switchSample] - renderedLeft[switchSample - 1])
        #expect(boundaryJumpLeft < 0.05)

        // After the new low-latency pipeline (1024 samples) + 4 ms fade-in settles,
        // the hard-left 1 kHz tone is present while the centered right channel stays suppressed.
        let steadyStart = switchSample + 2048
        let steadyLeftPeak = renderedLeft[steadyStart...].map { abs($0) }.max() ?? 0
        let steadyRightPeak = renderedRight[steadyStart...].map { abs($0) }.max() ?? 1
        #expect(steadyLeftPeak > 0.25)
        #expect(steadyRightPeak < 0.05)
    }

    @Test("LivePipelineDeclickState smoothly decays non-zero trailing samples and fades in after latency")
    func declickStateSmoothTransition() {
        var declick = LivePipelineDeclickState(sampleRate: 48_000)
        #expect(declick.fadeOutLength == 96)
        #expect(declick.fadeInLength == 192)

        // Prime trailing output sample to 0.8 / -0.6.
        var primeL: [Float] = [0.8]
        var primeR: [Float] = [-0.6]
        primeL.withUnsafeMutableBufferPointer { lBuf in
            primeR.withUnsafeMutableBufferPointer { rBuf in
                declick.apply(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: 1)
            }
        }

        let newLatency = 1024
        declick.beginTransition(newPipelineLatencySamples: newLatency)

        let totalFrames = newLatency + declick.fadeInLength + 64
        // Seed pre-latency frames with non-zero ringing to verify they are suppressed cleanly.
        var outL = [Float](repeating: 0.3, count: totalFrames)
        var outR = [Float](repeating: -0.3, count: totalFrames)
        for index in newLatency..<totalFrames {
            outL[index] = 0.5
            outR[index] = -0.5
        }

        outL.withUnsafeMutableBufferPointer { lBuf in
            outR.withUnsafeMutableBufferPointer { rBuf in
                declick.apply(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: totalFrames)
            }
        }

        // Sample 0 starts near the prior trailing value and decays monotonically to 0 within fadeOutLength.
        #expect(abs(outL[0] - 0.8) < 0.01)
        #expect(abs(outR[0] - (-0.6)) < 0.01)
        #expect(outL[declick.fadeOutLength - 1] > 0.0)
        #expect(outL[declick.fadeOutLength - 1] < 0.01)
        #expect(outL[declick.fadeOutLength] == 0.0)
        #expect(outR[declick.fadeOutLength] == 0.0)

        // After latencySamples, output fades smoothly from ~0 to 0.5 / -0.5 across fadeInLength.
        #expect(outL[newLatency] > 0.0 && outL[newLatency] < 0.01)
        #expect(abs(outL[newLatency + declick.fadeInLength / 2] - 0.25) < 0.02)
        #expect(abs(outL[newLatency + declick.fadeInLength] - 0.5) < 1e-6)
        #expect(abs(outR[newLatency + declick.fadeInLength] - (-0.5)) < 1e-6)
    }

    @Test("In-place FFT switch keeps active RealtimePitchShiftStage running without discontinuity errors")
    func inPlaceSwitchWithActivePitchShiftStage() throws {
        let sampleRate = 48_000.0
        let pitchControlStore = PitchShiftControlStore(initial: PitchTranspose(semitones: 3), isBypassed: false)
        let pitchStage = try RealtimePitchShiftStage(
            sampleRate: sampleRate,
            maxFrames: 4096,
            initialControl: pitchControlStore.load()
        )
        let initialPipeline = try StereoSTFTPipeline(configuration: .standard, sampleRate: sampleRate)
        let swapBox = LivePipelineSwapBox(initialPipeline: initialPipeline)
        defer { swapBox.releaseAllAfterAudioStopped() }

        var activePipeline = swapBox.initialUnmanagedPipeline
        var observedGeneration = LivePipelineSwapBox.initialGeneration
        var declick = LivePipelineDeclickState(sampleRate: sampleRate)
        let scratch = StereoRenderScratch(capacity: 4096)

        let layout = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 2
        )

        let blockSize = 512
        var postSwitchPeak: Float = 0
        for block in 0..<40 {
            if block == 16 {
                let lowLatency = try StereoSTFTPipeline(configuration: .lowLatency, sampleRate: sampleRate)
                swapBox.publish(lowLatency)
            }
            LivePipelineSwapBox.pollSwap(
                slot: swapBox.slotPointer,
                activePipeline: &activePipeline,
                observedGeneration: &observedGeneration,
                declickState: &declick
            )

            var input = [Float](repeating: 0, count: blockSize * 2)
            for frame in 0..<blockSize {
                let sample = Float(sin(2.0 * Double.pi * 440.0 * Double(block * blockSize + frame) / sampleRate)) * 0.5
                input[frame * 2] = sample
                input[frame * 2 + 1] = sample
            }
            let outInit = [Float](repeating: 0, count: blockSize * 2)
            withInterleavedBuffers(input: input, output: outInit) { inputList, outputList, extract in
                _ = withUnsafeMutablePointer(to: &declick) { declickPtr in
                    activePipeline._withUnsafeGuaranteedRef { pipeline in
                        AudioBufferRouter.routeWithPipeline(
                            input: inputList,
                            output: outputList,
                            layout: layout,
                            pipeline: pipeline,
                            scratch: scratch,
                            declickState: declickPtr,
                            pitchShiftStage: pitchStage,
                            pitchShiftControl: UnsafePointer(pitchControlStore.pointer)
                        )
                    }
                }
                let rendered = extract()
                for sample in rendered {
                    #expect(sample.isFinite)
                }
                if block >= 30 {
                    for sample in rendered {
                        postSwitchPeak = max(postSwitchPeak, abs(sample))
                    }
                }
            }
        }

        #expect(observedGeneration == 2)
        #expect(postSwitchPeak > 0.1)
    }

    @Test("Concurrent control-thread publishing and audio-thread polling remain memory-safe")
    func concurrentPublishAndAudioPolling() throws {
        let initial = try StereoSTFTPipeline(configuration: .standard, sampleRate: 48_000)
        let swapBox = LivePipelineSwapBox(initialPipeline: initial)

        final class AudioPollRunner: @unchecked Sendable {
            let swapBox: LivePipelineSwapBox
            var activePipeline: Unmanaged<StereoSTFTPipeline>
            var observedGeneration: UInt64
            var declick = LivePipelineDeclickState(sampleRate: 48_000)
            let stopFlag = UnsafeMutablePointer<PhaslitAtomicGeneration>.allocate(capacity: 1)

            init(swapBox: LivePipelineSwapBox) {
                self.swapBox = swapBox
                self.activePipeline = swapBox.initialUnmanagedPipeline
                self.observedGeneration = LivePipelineSwapBox.initialGeneration
                phaslit_atomic_generation_init(stopFlag)
            }

            deinit {
                stopFlag.deallocate()
            }

            func requestStop() {
                phaslit_atomic_generation_increment(stopFlag)
            }

            func run() {
                let inL = [Float](repeating: 0.25, count: 256)
                let inR = [Float](repeating: -0.25, count: 256)
                var outL = [Float](repeating: 0, count: 256)
                var outR = [Float](repeating: 0, count: 256)

                while phaslit_atomic_generation_load(stopFlag) == 0 {
                    LivePipelineSwapBox.pollSwap(
                        slot: swapBox.slotPointer,
                        activePipeline: &activePipeline,
                        observedGeneration: &observedGeneration,
                        declickState: &declick
                    )
                    inL.withUnsafeBufferPointer { inLPtr in
                        inR.withUnsafeBufferPointer { inRPtr in
                            outL.withUnsafeMutableBufferPointer { outLPtr in
                                outR.withUnsafeMutableBufferPointer { outRPtr in
                                    activePipeline._withUnsafeGuaranteedRef { pipeline in
                                        pipeline.process(
                                            inputLeft: inLPtr.baseAddress!,
                                            inputRight: inRPtr.baseAddress!,
                                            outputLeft: outLPtr.baseAddress!,
                                            outputRight: outRPtr.baseAddress!,
                                            frameCount: 256
                                        )
                                    }
                                    declick.apply(
                                        left: outLPtr.baseAddress!,
                                        right: outRPtr.baseAddress!,
                                        frameCount: 256
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }

        let runner = AudioPollRunner(swapBox: swapBox)
        let done = DispatchSemaphore(value: 0)
        let threads = ManagedTestThreadGroup()
        defer { threads.waitAllOrFail() }
        threads.spawn(
            onComplete: { done.signal() },
            body: {
                runner.run()
            }
        )

        for iteration in 0..<24 {
            let config: DSPConfiguration = iteration.isMultiple(of: 2) ? .lowLatency : .standard
            let pipeline = try StereoSTFTPipeline(configuration: config, sampleRate: 48_000)
            swapBox.publish(pipeline)
            if iteration.isMultiple(of: 3) {
                Thread.sleep(forTimeInterval: 0.001)
            }
        }

        runner.requestStop()
        #expect(done.wait(timeout: .now() + 5.0) == .success)
        #expect(threads.waitAll())

        // Once the simulated audio thread has exited, release all remaining pipelines.
        swapBox.releaseAllAfterAudioStopped()
        #expect(swapBox.retiredCount == 0)
    }

    private func withInterleavedBuffers(
        input: [Float],
        output: [Float],
        body: (
            UnsafePointer<AudioBufferList>,
            UnsafeMutablePointer<AudioBufferList>,
            () -> [Float]
        ) -> Void
    ) {
        var inCopy = input
        var outCopy = output
        let outCount = outCopy.count
        let inByteSize = UInt32(inCopy.count * MemoryLayout<Float>.size)
        let outByteSize = UInt32(outCount * MemoryLayout<Float>.size)
        inCopy.withUnsafeMutableBytes { inRaw in
            outCopy.withUnsafeMutableBytes { outRaw in
                var inList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 2,
                        mDataByteSize: inByteSize,
                        mData: inRaw.baseAddress
                    )
                )
                var outList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 2,
                        mDataByteSize: outByteSize,
                        mData: outRaw.baseAddress
                    )
                )
                withUnsafePointer(to: &inList) { inListPtr in
                    withUnsafeMutablePointer(to: &outList) { outListPtr in
                        body(inListPtr, outListPtr) {
                            guard let base = outRaw.baseAddress?.assumingMemoryBound(to: Float.self) else {
                                return []
                            }
                            return Array(UnsafeBufferPointer(start: base, count: outCount))
                        }
                    }
                }
            }
        }
    }

    @Test("LiveHandoffMuteState passes through unmuted audio, fades out smoothly, and latches exact silence")
    func handoffMuteStateFadeOutAndSilence() {
        var muteState = LiveHandoffMuteState(sampleRate: 48_000)
        #expect(muteState.fadeOutLength == 192)
        #expect(!muteState.isMuted)
        #expect(!muteState.isFullySilent)

        var unmutedL: [Float] = [0.1, 0.25, 0.5, 0.8]
        var unmutedR: [Float] = [-0.1, -0.25, -0.5, -0.8]
        unmutedL.withUnsafeMutableBufferPointer { lPtr in
            unmutedR.withUnsafeMutableBufferPointer { rPtr in
                muteState.apply(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: lPtr.count)
            }
        }
        #expect(unmutedL == [0.1, 0.25, 0.5, 0.8])
        #expect(unmutedR == [-0.1, -0.25, -0.5, -0.8])

        muteState.armMute()
        #expect(muteState.isMuted)
        #expect(!muteState.isFullySilent)
        // Repeated armMute calls are idempotent and must not restart the fade.
        muteState.armMute()

        var fadeL = [Float](repeating: 1.0, count: 256)
        var fadeR = [Float](repeating: -1.0, count: 256)
        fadeL.withUnsafeMutableBufferPointer { lPtr in
            fadeR.withUnsafeMutableBufferPointer { rPtr in
                muteState.apply(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: lPtr.count)
            }
        }
        #expect(muteState.isFullySilent)
        // First sample starts just below 0.8 / -0.8 and decays monotonically to 0.
        #expect(fadeL[0] > 0.79 && fadeL[0] < 0.8)
        #expect(fadeR[0] < -0.79 && fadeR[0] > -0.8)
        for index in 1..<muteState.fadeOutLength {
            #expect(fadeL[index] <= fadeL[index - 1])
            #expect(fadeR[index] >= fadeR[index - 1])
        }
        // After fadeOutLength samples, output is exact zero.
        for index in muteState.fadeOutLength..<fadeL.count {
            #expect(fadeL[index] == 0)
            #expect(fadeR[index] == 0)
        }

        // Arming mute when already silent transitions immediately to fully silent.
        var silentState = LiveHandoffMuteState(sampleRate: 48_000)
        silentState.armMute()
        #expect(silentState.isMuted)
        #expect(silentState.isFullySilent)
    }
}
