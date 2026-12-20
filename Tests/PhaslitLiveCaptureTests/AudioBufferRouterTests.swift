import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP
import Testing

@testable import PhaslitLiveCapture

@Suite("AudioBufferRouter Tests")
struct AudioBufferRouterTests {
    @Test("Interleaved stereo input copies losslessly to interleaved stereo output")
    func interleavedStereoToInterleavedStereo() {
        let inputSamples: [Float] = [0.1, -0.2, 0.3, -0.4, 0.5, -0.6, 0.7, -0.8]
        var outputSamples = [Float](repeating: 99.0, count: 8)
        let layout = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 2
        )

        withAudioBufferList(buffers: [(channels: 2, samples: inputSamples)]) { inputList in
            withMutableAudioBufferList(buffers: [(channels: 2, samples: outputSamples)]) { outputList, extract in
                AudioBufferRouter.routePassthrough(input: inputList, output: outputList, layout: layout)
                outputSamples = extract()[0]
            }
        }

        #expect(outputSamples == inputSamples)
    }

    @Test("Interleaved stereo input maps to first two channels of 4-channel output and zeroes remaining channels")
    func interleavedStereoToMultiChannelOutput() {
        let inputSamples: [Float] = [0.25, -0.25, 0.5, -0.5]
        var outputSamples = [Float](repeating: 1.0, count: 8)
        let layout = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 4
        )

        withAudioBufferList(buffers: [(channels: 2, samples: inputSamples)]) { inputList in
            withMutableAudioBufferList(buffers: [(channels: 4, samples: outputSamples)]) { outputList, extract in
                AudioBufferRouter.routePassthrough(input: inputList, output: outputList, layout: layout)
                outputSamples = extract()[0]
            }
        }

        #expect(outputSamples == [0.25, -0.25, 0.0, 0.0, 0.5, -0.5, 0.0, 0.0])
    }

    @Test("Interleaved stereo input de-interleaves into planar stereo output")
    func interleavedStereoToNonInterleavedStereo() {
        let inputSamples: [Float] = [0.1, 0.2, 0.3, 0.4, 0.5, 0.6]
        var outLeft = [Float](repeating: 1.0, count: 3)
        var outRight = [Float](repeating: 1.0, count: 3)
        let layout = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: true,
            outputChannelsPerFrame: 2
        )

        withAudioBufferList(buffers: [(channels: 2, samples: inputSamples)]) { inputList in
            withMutableAudioBufferList(buffers: [(channels: 1, samples: outLeft), (channels: 1, samples: outRight)]) {
                outputList,
                extract in
                AudioBufferRouter.routePassthrough(input: inputList, output: outputList, layout: layout)
                let results = extract()
                outLeft = results[0]
                outRight = results[1]
            }
        }

        #expect(outLeft == [0.1, 0.3, 0.5])
        #expect(outRight == [0.2, 0.4, 0.6])
    }

    @Test("Non-interleaved stereo input interleaves into interleaved stereo output")
    func nonInterleavedStereoToInterleavedStereo() {
        let inLeft: [Float] = [0.1, 0.3, 0.5]
        let inRight: [Float] = [-0.2, -0.4, -0.6]
        var outputSamples = [Float](repeating: 1.0, count: 6)
        let layout = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 2,
            inputIsNonInterleaved: true,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 2
        )

        withAudioBufferList(buffers: [(channels: 1, samples: inLeft), (channels: 1, samples: inRight)]) { inputList in
            withMutableAudioBufferList(buffers: [(channels: 2, samples: outputSamples)]) { outputList, extract in
                AudioBufferRouter.routePassthrough(input: inputList, output: outputList, layout: layout)
                outputSamples = extract()[0]
            }
        }

        #expect(outputSamples == [0.1, -0.2, 0.3, -0.4, 0.5, -0.6])
    }

    @Test("Non-interleaved stereo input copies directly to non-interleaved stereo output")
    func nonInterleavedStereoToNonInterleavedStereo() {
        let inLeft: [Float] = [0.2, 0.4, 0.6]
        let inRight: [Float] = [-0.1, -0.3, -0.5]
        var outLeft = [Float](repeating: 1.0, count: 3)
        var outRight = [Float](repeating: 1.0, count: 3)
        let layout = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 2,
            inputIsNonInterleaved: true,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: true,
            outputChannelsPerFrame: 2
        )

        withAudioBufferList(buffers: [(channels: 1, samples: inLeft), (channels: 1, samples: inRight)]) { inputList in
            withMutableAudioBufferList(buffers: [(channels: 1, samples: outLeft), (channels: 1, samples: outRight)]) {
                outputList,
                extract in
                AudioBufferRouter.routePassthrough(input: inputList, output: outputList, layout: layout)
                let results = extract()
                outLeft = results[0]
                outRight = results[1]
            }
        }

        #expect(outLeft == inLeft)
        #expect(outRight == inRight)
    }

    @Test("Non-zero inputBufferOffset skips hardware microphone buffers and routes only Process Tap buffers")
    func skipsLeadingHardwareInputBuffers() {
        let micNoise: [Float] = [9.0, 9.0, 9.0, 9.0]
        let tapAudio: [Float] = [0.25, -0.75, 0.5, -0.5]
        var outputSamples = [Float](repeating: 1.0, count: 4)
        let layout = PassthroughLayout(
            inputBufferOffset: 1,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 2
        )

        withAudioBufferList(buffers: [(channels: 2, samples: micNoise), (channels: 2, samples: tapAudio)]) {
            inputList in
            withMutableAudioBufferList(buffers: [(channels: 2, samples: outputSamples)]) { outputList, extract in
                AudioBufferRouter.routePassthrough(input: inputList, output: outputList, layout: layout)
                outputSamples = extract()[0]
            }
        }

        #expect(outputSamples == tapAudio)
    }

    @Test("Shorter input zeroes trailing output frames and nil input outputs silence")
    func handlesShortAndNilInputsSafely() {
        let shortInput: [Float] = [0.5, -0.5]
        var outputSamples = [Float](repeating: 1.0, count: 6)
        let layout = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 2
        )

        withAudioBufferList(buffers: [(channels: 2, samples: shortInput)]) { inputList in
            withMutableAudioBufferList(buffers: [(channels: 2, samples: outputSamples)]) { outputList, extract in
                AudioBufferRouter.routePassthrough(input: inputList, output: outputList, layout: layout)
                outputSamples = extract()[0]
            }
        }
        #expect(outputSamples == [0.5, -0.5, 0.0, 0.0, 0.0, 0.0])

        outputSamples = [Float](repeating: 1.0, count: 4)
        withMutableAudioBufferList(buffers: [(channels: 2, samples: outputSamples)]) { outputList, extract in
            AudioBufferRouter.routePassthrough(input: nil, output: outputList, layout: layout)
            outputSamples = extract()[0]
        }
        #expect(outputSamples == [0.0, 0.0, 0.0, 0.0])
    }

    @Test("Mono input duplicates to stereo output and stereo input downmixes to mono output")
    func monoAndStereoConversions() {
        let monoInput: [Float] = [0.4, -0.8]
        var stereoOut = [Float](repeating: 1.0, count: 4)
        let monoToStereo = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 1,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 2
        )

        withAudioBufferList(buffers: [(channels: 1, samples: monoInput)]) { inputList in
            withMutableAudioBufferList(buffers: [(channels: 2, samples: stereoOut)]) { outputList, extract in
                AudioBufferRouter.routePassthrough(input: inputList, output: outputList, layout: monoToStereo)
                stereoOut = extract()[0]
            }
        }
        #expect(stereoOut == [0.4, 0.4, -0.8, -0.8])

        let stereoInput: [Float] = [0.2, 0.6, -0.4, 0.4]
        var monoOut = [Float](repeating: 1.0, count: 2)
        let stereoToMono = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 1
        )

        withAudioBufferList(buffers: [(channels: 2, samples: stereoInput)]) { inputList in
            withMutableAudioBufferList(buffers: [(channels: 1, samples: monoOut)]) { outputList, extract in
                AudioBufferRouter.routePassthrough(input: inputList, output: outputList, layout: stereoToMono)
                monoOut = extract()[0]
            }
        }
        #expect(monoOut == [0.4, 0.0])
    }

    @Test("PassthroughLayout resolves offset for composite audio interfaces and rejects non-Float32 formats")
    func layoutResolution() throws {
        let floatStereoInterleaved = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let floatStereoPlanar = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        let layout = try PassthroughLayout.resolve(
            tapFormat: floatStereoInterleaved,
            outputFormat: floatStereoPlanar,
            outputDeviceInputBufferCount: 2,
            aggregateInputBufferChannelCounts: [1, 1, 2]
        )
        #expect(layout.inputBufferOffset == 2)
        #expect(layout.inputBufferCount == 1)
        #expect(!layout.inputIsNonInterleaved)
        #expect(layout.outputIsNonInterleaved)

        let int16PCM = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        #expect(throws: AudioCaptureError.self) {
            _ = try PassthroughLayout.resolve(
                tapFormat: int16PCM,
                outputFormat: floatStereoInterleaved,
                outputDeviceInputBufferCount: 0,
                aggregateInputBufferChannelCounts: [2]
            )
        }
    }

    @Test("routeWithPipeline reconstructs interleaved stereo audio with exact STFT latency across chunks")
    func routeWithPipelineInterleavedStereo() throws {
        let pipeline = try StereoSTFTPipeline()
        // Intentionally use a small scratch capacity (192) to exercise multi-chunk bridging per callback.
        let scratch = StereoRenderScratch(capacity: 192)
        let latency = pipeline.latencySamples
        let totalFrames = 6144
        let blockSize = 512

        let layout = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 2
        )

        var inputInterleaved = [Float](repeating: 0, count: totalFrames * 2)
        for frame in 0..<totalFrames {
            let phase = Double(frame) / 48_000.0
            inputInterleaved[frame * 2] = Float(sin(2.0 * Double.pi * 440.0 * phase))
            inputInterleaved[frame * 2 + 1] = Float(cos(2.0 * Double.pi * 880.0 * phase))
        }

        var outputInterleaved: [Float] = []
        outputInterleaved.reserveCapacity(totalFrames * 2)

        for startFrame in stride(from: 0, to: totalFrames, by: blockSize) {
            let frameCount = min(blockSize, totalFrames - startFrame)
            let inChunk = Array(inputInterleaved[(startFrame * 2)..<((startFrame + frameCount) * 2)])
            let outInit = [Float](repeating: 99.0, count: frameCount * 2)

            withAudioBufferList(buffers: [(channels: 2, samples: inChunk)]) { inputList in
                withMutableAudioBufferList(buffers: [(channels: 2, samples: outInit)]) { outputList, extract in
                    AudioBufferRouter.routeWithPipeline(
                        input: inputList,
                        output: outputList,
                        layout: layout,
                        pipeline: pipeline,
                        scratch: scratch
                    )
                    outputInterleaved.append(contentsOf: extract()[0])
                }
            }
        }

        var maxErr: Float = 0
        for frame in 0..<(totalFrames - latency) {
            let leftErr = abs(inputInterleaved[frame * 2] - outputInterleaved[(frame + latency) * 2])
            let rightErr = abs(inputInterleaved[frame * 2 + 1] - outputInterleaved[(frame + latency) * 2 + 1])
            maxErr = max(maxErr, max(leftErr, rightErr))
        }
        #expect(maxErr < 1e-5)
    }

    @Test("routeWithPipeline handles non-interleaved input with offset, multi-channel output, and nil input")
    func routeWithPipelinePlanarOffsetAndMultiChannel() throws {
        let pipeline = try StereoSTFTPipeline(configuration: DSPConfiguration(fftSize: 256, hopSize: 64))
        let scratch = StereoRenderScratch(capacity: 512)
        let latency = pipeline.latencySamples
        let totalFrames = 1024

        let layout = PassthroughLayout(
            inputBufferOffset: 1,
            inputBufferCount: 2,
            inputIsNonInterleaved: true,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 4
        )

        let micNoise = [Float](repeating: 5.0, count: totalFrames)
        let inLeft = (0..<totalFrames).map { Float(sin(Double($0) * 0.1)) }
        let inRight = (0..<totalFrames).map { Float(cos(Double($0) * 0.2)) }
        var outMulti = [Float](repeating: 1.0, count: totalFrames * 4)

        withAudioBufferList(
            buffers: [
                (channels: 1, samples: micNoise),
                (channels: 1, samples: inLeft),
                (channels: 1, samples: inRight),
            ]
        ) { inputList in
            withMutableAudioBufferList(buffers: [(channels: 4, samples: outMulti)]) { outputList, extract in
                AudioBufferRouter.routeWithPipeline(
                    input: inputList,
                    output: outputList,
                    layout: layout,
                    pipeline: pipeline,
                    scratch: scratch
                )
                outMulti = extract()[0]
            }
        }

        for frame in 0..<(totalFrames - latency) {
            let outBase = (frame + latency) * 4
            #expect(abs(inLeft[frame] - outMulti[outBase]) < 1e-5)
            #expect(abs(inRight[frame] - outMulti[outBase + 1]) < 1e-5)
            #expect(outMulti[outBase + 2] == 0.0)
            #expect(outMulti[outBase + 3] == 0.0)
        }

        var silenceOut = [Float](repeating: 1.0, count: 16)
        withMutableAudioBufferList(buffers: [(channels: 4, samples: silenceOut)]) { outputList, extract in
            AudioBufferRouter.routeWithPipeline(
                input: nil,
                output: outputList,
                layout: layout,
                pipeline: pipeline,
                scratch: scratch
            )
            silenceOut = extract()[0]
        }
        #expect(silenceOut == [Float](repeating: 0.0, count: 16))
    }

    @Test("routeWithPipeline tracks live SpatialParameterStore updates across isolate, bypass, cut, and mono monitor")
    func routeWithPipelineLiveSpatialParameterUpdates() throws {
        let store = SpatialParameterStore(
            initial: SpatialParameters(
                pan: 0.0, width: 0.3, mode: .isolate, depth: 1.0, monoMonitor: false, bypass: false)
        )
        let processor = SpatialIsolationProcessor(parameterStore: store, smoothingFactor: 0.5)
        let pipeline = try StereoSTFTPipeline(
            configuration: DSPConfiguration(fftSize: 2048, hopSize: 512),
            spectralProcessor: processor
        )
        let scratch = StereoRenderScratch(capacity: 4096)
        let layout = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 2
        )

        let sampleRate = 48_000.0
        let leftFreq = 468.75  // Bin 20 at 48 kHz / 2048
        let centerFreq = 1_125.0  // Bin 48 at 48 kHz / 2048
        let blockFrames = 512
        let blocksPerPhase = 24
        var sampleCursor = 0

        func runPhase(blocks: Int) -> (left: [Float], right: [Float]) {
            var outLeft: [Float] = []
            var outRight: [Float] = []
            outLeft.reserveCapacity(blocks * blockFrames)
            outRight.reserveCapacity(blocks * blockFrames)

            for _ in 0..<blocks {
                var interleavedIn = [Float](repeating: 0, count: blockFrames * 2)
                for frame in 0..<blockFrames {
                    let t = Double(sampleCursor + frame) / sampleRate
                    let hardLeftTone = Float(0.4 * sin(2.0 * Double.pi * leftFreq * t))
                    let centerTone = Float(0.4 * sin(2.0 * Double.pi * centerFreq * t))
                    interleavedIn[frame * 2] = hardLeftTone + centerTone * 0.70710677
                    interleavedIn[frame * 2 + 1] = centerTone * 0.70710677
                }
                sampleCursor += blockFrames

                let outInit = [Float](repeating: 0, count: blockFrames * 2)
                withAudioBufferList(buffers: [(channels: 2, samples: interleavedIn)]) { inputList in
                    withMutableAudioBufferList(buffers: [(channels: 2, samples: outInit)]) { outputList, extract in
                        AudioBufferRouter.routeWithPipeline(
                            input: inputList,
                            output: outputList,
                            layout: layout,
                            pipeline: pipeline,
                            scratch: scratch
                        )
                        let routed = extract()[0]
                        for frame in 0..<blockFrames {
                            let lSample = routed[frame * 2]
                            let rSample = routed[frame * 2 + 1]
                            #expect(lSample.isFinite)
                            #expect(rSample.isFinite)
                            outLeft.append(lSample)
                            outRight.append(rSample)
                        }
                    }
                }
            }
            return (outLeft, outRight)
        }

        // Phase 1: Isolate center -> L and R steady-state energy should closely match (hard-left tone suppressed).
        let phase1 = runPhase(blocks: blocksPerPhase)
        let tailRange = (phase1.left.count / 2)..<phase1.left.count
        let phase1DiffEnergy = rmsDifference(phase1.left[tailRange], phase1.right[tailRange])
        let phase1CenterEnergy = rms(phase1.right[tailRange])
        #expect(phase1CenterEnergy > 0.15)
        #expect(phase1DiffEnergy < phase1CenterEnergy * 0.15)

        // Phase 2: Bypass ON -> original stereo asymmetry (hard-left tone) returns intact.
        store.update { $0.bypass = true }
        let phase2 = runPhase(blocks: blocksPerPhase)
        let phase2DiffEnergy = rmsDifference(phase2.left[tailRange], phase2.right[tailRange])
        #expect(phase2DiffEnergy > 0.2)

        // Phase 3: Bypass OFF, Cut center -> center tone drops while hard-left remains strong on L.
        store.update {
            $0.bypass = false
            $0.mode = .cut
            $0.pan = 0.0
        }
        let phase3 = runPhase(blocks: blocksPerPhase)
        let phase3LeftEnergy = rms(phase3.left[tailRange])
        let phase3RightEnergy = rms(phase3.right[tailRange])
        #expect(phase3LeftEnergy > 0.2)
        #expect(phase3RightEnergy < phase3LeftEnergy * 0.15)

        // Phase 4: Isolate hard-left with Mono Monitor ON -> both ears carry identical isolated signal.
        store.update {
            $0.mode = .isolate
            $0.pan = -1.0
            $0.monoMonitor = true
        }
        let phase4 = runPhase(blocks: blocksPerPhase)
        let phase4MonoDiff = rmsDifference(phase4.left[tailRange], phase4.right[tailRange])
        let phase4MonoLevel = rms(phase4.left[tailRange])
        #expect(phase4MonoLevel > 0.1)
        #expect(phase4MonoDiff < 1e-4)
    }

    @Test("routeWithPipeline handles planar stereo/mono outputs, mono inputs, and invalid buffer guards")
    func routeWithPipelinePlanarMonoAndBoundaryGuards() throws {
        let pipeline = try StereoSTFTPipeline(configuration: DSPConfiguration(fftSize: 256, hopSize: 64))
        let scratch = StereoRenderScratch(capacity: 512)
        let latency = pipeline.latencySamples
        let totalFrames = 1024

        // 1. Planar mono input -> planar stereo output (input duplicates to both channels)
        let monoWave = (0..<totalFrames).map { Float(0.5 * sin(Double($0) * 0.12)) }
        let planarMonoToPlanarStereo = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: true,
            inputChannelsPerFrame: 1,
            outputIsNonInterleaved: true,
            outputChannelsPerFrame: 2
        )
        var planarOutL = [Float](repeating: 0, count: totalFrames)
        var planarOutR = [Float](repeating: 0, count: totalFrames)
        withAudioBufferList(buffers: [(channels: 1, samples: monoWave)]) { inList in
            withMutableAudioBufferList(
                buffers: [
                    (channels: 1, samples: planarOutL),
                    (channels: 1, samples: planarOutR),
                ]
            ) { outList, extract in
                let routed = AudioBufferRouter.routeWithPipeline(
                    input: inList,
                    output: outList,
                    layout: planarMonoToPlanarStereo,
                    pipeline: pipeline,
                    scratch: scratch
                )
                #expect(routed == totalFrames)
                let results = extract()
                planarOutL = results[0]
                planarOutR = results[1]
            }
        }
        for frame in 0..<(totalFrames - latency) {
            #expect(abs(planarOutL[frame + latency] - monoWave[frame]) < 1e-5)
            #expect(abs(planarOutR[frame + latency] - monoWave[frame]) < 1e-5)
        }

        // 2. Interleaved mono input -> planar mono output (downmixes L/R average)
        pipeline.reset()
        let interleavedMonoToPlanarMono = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 1,
            outputIsNonInterleaved: true,
            outputChannelsPerFrame: 1
        )
        var planarMonoOut = [Float](repeating: 0, count: totalFrames)
        withAudioBufferList(buffers: [(channels: 1, samples: monoWave)]) { inList in
            withMutableAudioBufferList(buffers: [(channels: 1, samples: planarMonoOut)]) { outList, extract in
                let routed = AudioBufferRouter.routeWithPipeline(
                    input: inList,
                    output: outList,
                    layout: interleavedMonoToPlanarMono,
                    pipeline: pipeline,
                    scratch: scratch
                )
                #expect(routed == totalFrames)
                planarMonoOut = extract()[0]
            }
        }
        for frame in 0..<(totalFrames - latency) {
            #expect(abs(planarMonoOut[frame + latency] - monoWave[frame]) < 1e-5)
        }

        // 3. Interleaved stereo input -> interleaved mono output (downmixes L/R average)
        pipeline.reset()
        var interleavedStereo = [Float](repeating: 0, count: totalFrames * 2)
        for frame in 0..<totalFrames {
            interleavedStereo[frame * 2] = monoWave[frame]
            interleavedStereo[frame * 2 + 1] = monoWave[frame] * 0.5
        }
        let stereoToInterleavedMono = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 1
        )
        var interleavedMonoOut = [Float](repeating: 0, count: totalFrames)
        withAudioBufferList(buffers: [(channels: 2, samples: interleavedStereo)]) { inList in
            withMutableAudioBufferList(buffers: [(channels: 1, samples: interleavedMonoOut)]) { outList, extract in
                let routed = AudioBufferRouter.routeWithPipeline(
                    input: inList,
                    output: outList,
                    layout: stereoToInterleavedMono,
                    pipeline: pipeline,
                    scratch: scratch
                )
                #expect(routed == totalFrames)
                interleavedMonoOut = extract()[0]
            }
        }
        for frame in 0..<(totalFrames - latency) {
            let expected = (monoWave[frame] + monoWave[frame] * 0.5) * 0.5
            #expect(abs(interleavedMonoOut[frame + latency] - expected) < 1e-5)
        }

        // 4. Boundary guards: nil output, out-of-range offset, empty / nil mData buffers
        #expect(
            AudioBufferRouter.routeWithPipeline(
                input: nil,
                output: nil,
                layout: stereoToInterleavedMono,
                pipeline: pipeline,
                scratch: scratch
            ) == 0
        )

        let outOfRangeLayout = PassthroughLayout(
            inputBufferOffset: 3,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 2
        )
        withAudioBufferList(buffers: [(channels: 2, samples: [0.5, -0.5])]) { inList in
            withMutableAudioBufferList(buffers: [(channels: 2, samples: [9.0, 9.0])]) { outList, extract in
                let routed = AudioBufferRouter.routeWithPipeline(
                    input: inList,
                    output: outList,
                    layout: outOfRangeLayout,
                    pipeline: pipeline,
                    scratch: scratch
                )
                #expect(routed == 0)
                #expect(extract()[0] == [0.0, 0.0])
            }
        }

        // Nil mData in input/output returns 0 safely without crashing.
        var emptyInList = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 0, mData: nil)
        )
        var emptyOutList = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 0, mData: nil)
        )
        withUnsafePointer(to: &emptyInList) { inPtr in
            withUnsafeMutablePointer(to: &emptyOutList) { outPtr in
                #expect(
                    AudioBufferRouter.routeWithPipeline(
                        input: inPtr,
                        output: outPtr,
                        layout: stereoToInterleavedMono,
                        pipeline: pipeline,
                        scratch: scratch
                    ) == 0
                )
                #expect(
                    AudioBufferRouter.routeWithPipeline(
                        input: inPtr,
                        output: outPtr,
                        layout: planarMonoToPlanarStereo,
                        pipeline: pipeline,
                        scratch: scratch
                    ) == 0
                )
            }
        }
    }

    @Test("PassthroughLayout resolves fallback offsets and rejects non-PCM or zero-channel formats")
    func layoutFallbackOffsetsAndRejections() throws {
        let planarStereo = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        // Fallback 1: aggregate count < outputDeviceInputBufferCount + tapBufferCount, but >= tapBufferCount
        let trailingOffsetLayout = try PassthroughLayout.resolve(
            tapFormat: planarStereo,
            outputFormat: planarStereo,
            outputDeviceInputBufferCount: 4,
            aggregateInputBufferChannelCounts: [1, 1, 1]
        )
        #expect(trailingOffsetLayout.inputBufferOffset == 1)
        #expect(trailingOffsetLayout.inputBufferCount == 2)

        // Fallback 2: aggregate count < tapBufferCount -> offset 0
        let zeroOffsetLayout = try PassthroughLayout.resolve(
            tapFormat: planarStereo,
            outputFormat: planarStereo,
            outputDeviceInputBufferCount: 4,
            aggregateInputBufferChannelCounts: [1]
        )
        #expect(zeroOffsetLayout.inputBufferOffset == 0)

        var nonPCM = planarStereo
        nonPCM.mFormatID = kAudioFormatMPEG4AAC
        #expect(throws: AudioCaptureError.self) {
            _ = try PassthroughLayout.resolve(
                tapFormat: nonPCM,
                outputFormat: planarStereo,
                outputDeviceInputBufferCount: 0,
                aggregateInputBufferChannelCounts: [1, 1]
            )
        }

        var zeroChannel = planarStereo
        zeroChannel.mChannelsPerFrame = 0
        #expect(throws: AudioCaptureError.self) {
            _ = try PassthroughLayout.resolve(
                tapFormat: planarStereo,
                outputFormat: zeroChannel,
                outputDeviceInputBufferCount: 0,
                aggregateInputBufferChannelCounts: [1, 1]
            )
        }
    }

    @Test("routePassthrough covers planar/interleaved mono conversions and boundary guards")
    func routePassthroughMonoAndGuardMatrix() {
        let baseLayout = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 1,
            outputIsNonInterleaved: true,
            outputChannelsPerFrame: 2
        )

        // Nil output and out-of-range offset are safe no-ops.
        AudioBufferRouter.routePassthrough(input: nil, output: nil, layout: baseLayout)
        let badOffset = PassthroughLayout(
            inputBufferOffset: 5,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 1,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 1
        )
        withAudioBufferList(buffers: [(channels: 1, samples: [0.5])]) { inList in
            withMutableAudioBufferList(buffers: [(channels: 1, samples: [9.0])]) { outList, extract in
                AudioBufferRouter.routePassthrough(input: inList, output: outList, layout: badOffset)
                #expect(extract()[0] == [0.0])
            }
        }

        // Interleaved mono -> planar stereo
        withAudioBufferList(buffers: [(channels: 1, samples: [0.25, -0.75])]) { inList in
            withMutableAudioBufferList(
                buffers: [(channels: 1, samples: [0, 0]), (channels: 1, samples: [0, 0])]
            ) { outList, extract in
                AudioBufferRouter.routePassthrough(input: inList, output: outList, layout: baseLayout)
                let res = extract()
                #expect(res[0] == [0.25, -0.75])
                #expect(res[1] == [0.25, -0.75])
            }
        }

        // Interleaved stereo -> planar mono (downmix) & interleaved mono -> planar mono (direct copy)
        let interleavedStereoToPlanarMono = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: true,
            outputChannelsPerFrame: 1
        )
        withAudioBufferList(buffers: [(channels: 2, samples: [0.2, 0.8, -0.4, 0.4])]) { inList in
            withMutableAudioBufferList(buffers: [(channels: 1, samples: [0, 0])]) { outList, extract in
                AudioBufferRouter.routePassthrough(
                    input: inList, output: outList, layout: interleavedStereoToPlanarMono)
                #expect(extract()[0] == [0.5, 0.0])
            }
        }
        withAudioBufferList(buffers: [(channels: 1, samples: [0.3, -0.6])]) { inList in
            withMutableAudioBufferList(buffers: [(channels: 1, samples: [0, 0])]) { outList, extract in
                AudioBufferRouter.routePassthrough(
                    input: inList, output: outList, layout: interleavedStereoToPlanarMono)
                #expect(extract()[0] == [0.3, -0.6])
            }
        }

        // Interleaved mono -> interleaved mono
        let monoToMono = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 1,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 1
        )
        withAudioBufferList(buffers: [(channels: 1, samples: [0.1, -0.2])]) { inList in
            withMutableAudioBufferList(buffers: [(channels: 1, samples: [0, 0])]) { outList, extract in
                AudioBufferRouter.routePassthrough(input: inList, output: outList, layout: monoToMono)
                #expect(extract()[0] == [0.1, -0.2])
            }
        }

        // Planar mono -> planar stereo, planar mono, interleaved stereo, interleaved mono
        let planarMonoToPlanarStereo = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: true,
            inputChannelsPerFrame: 1,
            outputIsNonInterleaved: true,
            outputChannelsPerFrame: 2
        )
        withAudioBufferList(buffers: [(channels: 1, samples: [0.4, -0.4])]) { inList in
            withMutableAudioBufferList(
                buffers: [(channels: 1, samples: [0, 0]), (channels: 1, samples: [0, 0])]
            ) { outList, extract in
                AudioBufferRouter.routePassthrough(input: inList, output: outList, layout: planarMonoToPlanarStereo)
                let res = extract()
                #expect(res[0] == [0.4, -0.4])
                #expect(res[1] == [0.4, -0.4])
            }
            withMutableAudioBufferList(buffers: [(channels: 1, samples: [0, 0])]) { outList, extract in
                AudioBufferRouter.routePassthrough(input: inList, output: outList, layout: planarMonoToPlanarStereo)
                #expect(extract()[0] == [0.4, -0.4])
            }
        }

        let planarStereoToPlanarMono = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 2,
            inputIsNonInterleaved: true,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: true,
            outputChannelsPerFrame: 1
        )
        withAudioBufferList(buffers: [(channels: 1, samples: [0.25, -0.75]), (channels: 1, samples: [0.75, 0.25])]) {
            inList in
            withMutableAudioBufferList(buffers: [(channels: 1, samples: [0, 0])]) { outList, extract in
                AudioBufferRouter.routePassthrough(input: inList, output: outList, layout: planarStereoToPlanarMono)
                #expect(extract()[0] == [0.5, -0.25])
            }
        }

        let planarMonoToInterleaved = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: true,
            inputChannelsPerFrame: 1,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 2
        )
        withAudioBufferList(buffers: [(channels: 1, samples: [0.7, -0.3])]) { inList in
            withMutableAudioBufferList(buffers: [(channels: 2, samples: [0, 0, 0, 0])]) { outList, extract in
                AudioBufferRouter.routePassthrough(input: inList, output: outList, layout: planarMonoToInterleaved)
                #expect(extract()[0] == [0.7, 0.7, -0.3, -0.3])
            }
            withMutableAudioBufferList(buffers: [(channels: 1, samples: [0, 0])]) { outList, extract in
                AudioBufferRouter.routePassthrough(input: inList, output: outList, layout: planarMonoToInterleaved)
                #expect(extract()[0] == [0.7, -0.3])
            }
        }

        let planarStereoToInterleavedMono = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 2,
            inputIsNonInterleaved: true,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 1
        )
        withAudioBufferList(buffers: [(channels: 1, samples: [0.2, 0.4]), (channels: 1, samples: [0.8, -0.4])]) {
            inList in
            withMutableAudioBufferList(buffers: [(channels: 1, samples: [0, 0])]) { outList, extract in
                AudioBufferRouter.routePassthrough(
                    input: inList, output: outList, layout: planarStereoToInterleavedMono)
                #expect(extract()[0] == [0.5, 0.0])
            }
        }
    }

    @Test("routeWithPipeline applies wet makeup gain, restores 0 dB on bypass, and limits overs")
    func routeWithPipelineMakeupGainAndClipProtection() throws {
        let store = SpatialParameterStore(
            initial: SpatialParameters(
                pan: 0.0,
                width: 0.4,
                mode: .isolate,
                depth: 1.0,
                bypass: false,
                makeupGainDb: 0.0
            )
        )
        let processor = SpatialIsolationProcessor(parameterStore: store, smoothingFactor: 1.0)
        let pipeline = try StereoSTFTPipeline(
            configuration: DSPConfiguration(fftSize: 2048, hopSize: 512),
            spectralProcessor: processor
        )
        let scratch = StereoRenderScratch(capacity: 4096)
        let layout = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 2
        )

        let sampleRate = 48_000.0
        let blockFrames = 512
        var sampleCursor = 0

        func runPhase(blocks: Int, amplitude: Float) -> (left: [Float], right: [Float]) {
            var outLeft: [Float] = []
            var outRight: [Float] = []
            outLeft.reserveCapacity(blocks * blockFrames)
            outRight.reserveCapacity(blocks * blockFrames)

            for _ in 0..<blocks {
                var interleavedIn = [Float](repeating: 0, count: blockFrames * 2)
                for frame in 0..<blockFrames {
                    let t = Double(sampleCursor + frame) / sampleRate
                    let tone = amplitude * Float(sin(2.0 * Double.pi * 1_000.0 * t))
                    interleavedIn[frame * 2] = tone
                    interleavedIn[frame * 2 + 1] = tone
                }
                sampleCursor += blockFrames

                let outInit = [Float](repeating: 0, count: blockFrames * 2)
                withAudioBufferList(buffers: [(channels: 2, samples: interleavedIn)]) { inputList in
                    withMutableAudioBufferList(buffers: [(channels: 2, samples: outInit)]) { outputList, extract in
                        AudioBufferRouter.routeWithPipeline(
                            input: inputList,
                            output: outputList,
                            layout: layout,
                            pipeline: pipeline,
                            scratch: scratch
                        )
                        let routed = extract()[0]
                        for frame in 0..<blockFrames {
                            outLeft.append(routed[frame * 2])
                            outRight.append(routed[frame * 2 + 1])
                        }
                    }
                }
            }
            return (outLeft, outRight)
        }

        let tailCount = 4_096
        let phase0 = runPhase(blocks: 20, amplitude: 0.1)
        let rms0 = rms(phase0.left[(phase0.left.count - tailCount)...])

        store.update { $0.makeupGainDb = 6.0 }
        let phase6 = runPhase(blocks: 20, amplitude: 0.1)
        let rms6 = rms(phase6.left[(phase6.left.count - tailCount)...])
        let expectedRatio6 = SpatialIsolationProcessor.linearGain(fromDb: 6.0)
        #expect(rms0 > 0.05)
        #expect(abs((rms6 / rms0) - expectedRatio6) < 0.03)

        store.update {
            $0.bypass = true
            $0.makeupGainDb = 12.0
        }
        let phaseBypass = runPhase(blocks: 20, amplitude: 0.1)
        let rmsBypass = rms(phaseBypass.left[(phaseBypass.left.count - tailCount)...])
        #expect(abs((rmsBypass / rms0) - 1.0) < 0.02)

        store.update {
            $0.bypass = false
            $0.makeupGainDb = 12.0
        }
        let phaseHot = runPhase(blocks: 20, amplitude: 0.85)
        #expect(phaseHot.left.allSatisfy { $0.isFinite && abs($0) <= 1.0 })
        #expect(phaseHot.right.allSatisfy { $0.isFinite && abs($0) <= 1.0 })
    }
}

private func rms(_ samples: ArraySlice<Float>) -> Float {
    guard !samples.isEmpty else {
        return 0
    }
    var sum: Float = 0
    for value in samples {
        sum += value * value
    }
    return sqrt(sum / Float(samples.count))
}

private func rmsDifference(_ lhs: ArraySlice<Float>, _ rhs: ArraySlice<Float>) -> Float {
    guard lhs.count == rhs.count, !lhs.isEmpty else {
        return 0
    }
    var sum: Float = 0
    for (left, right) in zip(lhs, rhs) {
        let diff = left - right
        sum += diff * diff
    }
    return sqrt(sum / Float(lhs.count))
}

// MARK: - AudioBufferList Test Helpers

private func withAudioBufferList(
    buffers: [(channels: UInt32, samples: [Float])],
    body: (UnsafePointer<AudioBufferList>) -> Void
) {
    withMutableAudioBufferList(buffers: buffers) { mutablePointer, _ in
        body(UnsafePointer(mutablePointer))
    }
}

private func withMutableAudioBufferList(
    buffers: [(channels: UInt32, samples: [Float])],
    body: (UnsafeMutablePointer<AudioBufferList>, () -> [[Float]]) -> Void
) {
    let bufferCount = buffers.count
    let byteSize =
        MemoryLayout<AudioBufferList>.size + max(0, bufferCount - 1) * MemoryLayout<AudioBuffer>.stride
    let rawList = UnsafeMutableRawPointer.allocate(
        byteCount: byteSize,
        alignment: MemoryLayout<AudioBufferList>.alignment
    )
    defer {
        rawList.deallocate()
    }

    var allocatedBuffers: [(pointer: UnsafeMutablePointer<Float>, count: Int)] = []
    defer {
        for entry in allocatedBuffers {
            entry.pointer.deallocate()
        }
    }

    let listPointer = rawList.assumingMemoryBound(to: AudioBufferList.self)
    listPointer.pointee.mNumberBuffers = UInt32(bufferCount)
    let audioBuffers = UnsafeMutableAudioBufferListPointer(listPointer)

    for (index, item) in buffers.enumerated() {
        let sampleCount = item.samples.count
        let ptr = UnsafeMutablePointer<Float>.allocate(capacity: max(1, sampleCount))
        for (sampleIndex, value) in item.samples.enumerated() {
            ptr[sampleIndex] = value
        }
        allocatedBuffers.append((ptr, sampleCount))
        audioBuffers[index] = AudioBuffer(
            mNumberChannels: item.channels,
            mDataByteSize: UInt32(sampleCount * MemoryLayout<Float>.size),
            mData: ptr
        )
    }

    body(listPointer) {
        allocatedBuffers.map { entry in
            Array(UnsafeBufferPointer(start: entry.pointer, count: entry.count))
        }
    }
}
