import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import Testing

@testable import PhaslitInputMonitor

@Suite("InputMonitorBufferRouter Tests")
struct InputMonitorBufferRouterTests {
    // MARK: - Layout Resolution

    @Test("InputMonitorLayout resolves single-device, aggregate offset, multi-stream, and rejects invalid formats")
    func layoutResolution() throws {
        let interleavedStereo = makeFloat32ASBD(channels: 2, nonInterleaved: false)
        let planarStereo = makeFloat32ASBD(channels: 2, nonInterleaved: true)
        let interleaved4Ch = makeFloat32ASBD(channels: 4, nonInterleaved: false)

        // Single device (interleaved stereo in -> planar stereo out)
        let singleLayout = try InputMonitorLayout.resolve(
            inputFormat: interleavedStereo,
            outputFormat: planarStereo,
            aggregateInputBufferChannelCounts: [2]
        )
        #expect(singleLayout.inputBufferOffset == 0)
        #expect(singleLayout.inputBufferCount == 1)
        #expect(!singleLayout.inputIsNonInterleaved)
        #expect(singleLayout.inputChannelCount == 2)
        #expect(singleLayout.outputBufferOffset == 0)
        #expect(singleLayout.outputBufferCount == 2)
        #expect(singleLayout.outputIsNonInterleaved)
        #expect(singleLayout.outputChannelCount == 2)

        // Cross-device aggregate: output sub-device has 2 planar mic buffers ahead of 4ch interleaved input device
        let aggregateLayout = try InputMonitorLayout.resolve(
            inputFormat: interleaved4Ch,
            outputFormat: interleavedStereo,
            leadingInputBufferCount: 2,
            aggregateInputBufferChannelCounts: [1, 1, 4]
        )
        #expect(aggregateLayout.inputBufferOffset == 2)
        #expect(aggregateLayout.inputBufferCount == 1)
        #expect(aggregateLayout.inputChannelCount == 4)

        // Multi-stream input device: two 2-channel interleaved buffers (4ch total) after 1 leading buffer
        let multiStreamLayout = try InputMonitorLayout.resolve(
            inputFormat: interleavedStereo,
            outputFormat: interleavedStereo,
            leadingInputBufferCount: 1,
            inputDeviceBufferChannelCounts: [2, 2],
            aggregateInputBufferChannelCounts: [2, 2, 2]
        )
        #expect(multiStreamLayout.inputBufferOffset == 1)
        #expect(multiStreamLayout.inputBufferCount == 2)
        #expect(multiStreamLayout.inputChannelCount == 4)

        // Rejects non-Float32 PCM formats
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
            _ = try InputMonitorLayout.resolve(
                inputFormat: int16PCM,
                outputFormat: interleavedStereo,
                aggregateInputBufferChannelCounts: [2]
            )
        }
        #expect(throws: AudioCaptureError.self) {
            _ = try InputMonitorLayout.resolve(
                inputFormat: interleavedStereo,
                outputFormat: int16PCM,
                aggregateInputBufferChannelCounts: [2]
            )
        }
    }

    // MARK: - Mono & Stereo Routing Across All Interleaved / Non-Interleaved Combinations

    @Test("Mono routing duplicates selected channel to both ears across all interleaved/planar combinations")
    func monoRoutingAllFormatCombinations() {
        let frames = 64
        let ch1 = makeSineWave(frames: frames, frequencyHz: 440, amplitude: 0.4)
        let ch2 = makeSineWave(frames: frames, frequencyHz: 880, amplitude: 0.7)

        let interleavedInput = interleave(channels: [ch1, ch2])
        let expectedCh2Interleaved = interleave(channels: [ch2, ch2])
        let params = InputMonitorParameters(gain: 1.0, channelRouting: .ch2Mono)

        // 1. Interleaved -> Interleaved
        do {
            var smoother = InputMonitorGainSmoother(initialGain: 1.0, sampleRate: 48_000)
            let layout = InputMonitorLayout(
                inputBufferOffset: 0,
                inputBufferCount: 1,
                inputIsNonInterleaved: false,
                inputChannelCount: 2,
                outputBufferCount: 1,
                outputIsNonInterleaved: false,
                outputChannelCount: 2
            )
            var outSamples = [Float](repeating: 99.0, count: frames * 2)
            withInputBufferList(buffers: [(channels: 2, samples: interleavedInput)]) { inList in
                withMutableOutputBufferList(buffers: [(channels: 2, samples: outSamples)]) { outList, extract in
                    let result = InputMonitorBufferRouter.route(
                        input: inList,
                        output: outList,
                        layout: layout,
                        parameters: params,
                        gainSmoother: &smoother
                    )
                    #expect(result.routedFrames == frames)
                    outSamples = extract()[0]
                }
            }
            assertArraysApproximatelyEqual(outSamples, expectedCh2Interleaved, tolerance: 1e-6)
        }

        // 2. Interleaved -> Non-interleaved
        do {
            var smoother = InputMonitorGainSmoother(initialGain: 1.0, sampleRate: 48_000)
            let layout = InputMonitorLayout(
                inputBufferOffset: 0,
                inputBufferCount: 1,
                inputIsNonInterleaved: false,
                inputChannelCount: 2,
                outputBufferCount: 2,
                outputIsNonInterleaved: true,
                outputChannelCount: 2
            )
            var outLeft = [Float](repeating: 1.0, count: frames)
            var outRight = [Float](repeating: 1.0, count: frames)
            withInputBufferList(buffers: [(channels: 2, samples: interleavedInput)]) { inList in
                withMutableOutputBufferList(
                    buffers: [(channels: 1, samples: outLeft), (channels: 1, samples: outRight)]
                ) { outList, extract in
                    let result = InputMonitorBufferRouter.route(
                        input: inList,
                        output: outList,
                        layout: layout,
                        parameters: params,
                        gainSmoother: &smoother
                    )
                    #expect(result.routedFrames == frames)
                    let outputs = extract()
                    outLeft = outputs[0]
                    outRight = outputs[1]
                }
            }
            assertArraysApproximatelyEqual(outLeft, ch2, tolerance: 1e-6)
            assertArraysApproximatelyEqual(outRight, ch2, tolerance: 1e-6)
        }

        // 3. Non-interleaved -> Interleaved
        do {
            var smoother = InputMonitorGainSmoother(initialGain: 1.0, sampleRate: 48_000)
            let layout = InputMonitorLayout(
                inputBufferOffset: 0,
                inputBufferCount: 2,
                inputIsNonInterleaved: true,
                inputChannelCount: 2,
                outputBufferCount: 1,
                outputIsNonInterleaved: false,
                outputChannelCount: 2
            )
            var outSamples = [Float](repeating: 1.0, count: frames * 2)
            withInputBufferList(buffers: [(channels: 1, samples: ch1), (channels: 1, samples: ch2)]) { inList in
                withMutableOutputBufferList(buffers: [(channels: 2, samples: outSamples)]) { outList, extract in
                    let result = InputMonitorBufferRouter.route(
                        input: inList,
                        output: outList,
                        layout: layout,
                        parameters: params,
                        gainSmoother: &smoother
                    )
                    #expect(result.routedFrames == frames)
                    outSamples = extract()[0]
                }
            }
            assertArraysApproximatelyEqual(outSamples, expectedCh2Interleaved, tolerance: 1e-6)
        }

        // 4. Non-interleaved -> Non-interleaved
        do {
            var smoother = InputMonitorGainSmoother(initialGain: 1.0, sampleRate: 48_000)
            let layout = InputMonitorLayout(
                inputBufferOffset: 0,
                inputBufferCount: 2,
                inputIsNonInterleaved: true,
                inputChannelCount: 2,
                outputBufferCount: 2,
                outputIsNonInterleaved: true,
                outputChannelCount: 2
            )
            var outLeft = [Float](repeating: 1.0, count: frames)
            var outRight = [Float](repeating: 1.0, count: frames)
            withInputBufferList(buffers: [(channels: 1, samples: ch1), (channels: 1, samples: ch2)]) { inList in
                withMutableOutputBufferList(
                    buffers: [(channels: 1, samples: outLeft), (channels: 1, samples: outRight)]
                ) { outList, extract in
                    let result = InputMonitorBufferRouter.route(
                        input: inList,
                        output: outList,
                        layout: layout,
                        parameters: params,
                        gainSmoother: &smoother
                    )
                    #expect(result.routedFrames == frames)
                    let outputs = extract()
                    outLeft = outputs[0]
                    outRight = outputs[1]
                }
            }
            assertArraysApproximatelyEqual(outLeft, ch2, tolerance: 1e-6)
            assertArraysApproximatelyEqual(outRight, ch2, tolerance: 1e-6)
        }
    }

    @Test("Stereo routing preserves L/R separation across all interleaved/planar combinations and 4-channel pairs")
    func stereoRoutingAllFormatCombinations() {
        let frames = 64
        let ch1 = makeSineWave(frames: frames, frequencyHz: 220, amplitude: 0.25)
        let ch2 = makeSineWave(frames: frames, frequencyHz: 330, amplitude: 0.35)
        let ch3 = makeSineWave(frames: frames, frequencyHz: 550, amplitude: 0.5)
        let ch4 = makeSineWave(frames: frames, frequencyHz: 770, amplitude: 0.65)

        let interleaved4Ch = interleave(channels: [ch1, ch2, ch3, ch4])
        let expected34Interleaved = interleave(channels: [ch3, ch4])
        let params = InputMonitorParameters(
            gain: 1.0,
            channelRouting: .stereo(leftChannelIndex: 2, rightChannelIndex: 3)
        )

        // 1. Interleaved 4ch -> Interleaved 2ch
        do {
            var smoother = InputMonitorGainSmoother(initialGain: 1.0, sampleRate: 48_000)
            let layout = InputMonitorLayout(
                inputBufferOffset: 0,
                inputBufferCount: 1,
                inputIsNonInterleaved: false,
                inputChannelCount: 4,
                outputBufferCount: 1,
                outputIsNonInterleaved: false,
                outputChannelCount: 2
            )
            var outSamples = [Float](repeating: 1.0, count: frames * 2)
            withInputBufferList(buffers: [(channels: 4, samples: interleaved4Ch)]) { inList in
                withMutableOutputBufferList(buffers: [(channels: 2, samples: outSamples)]) { outList, extract in
                    let result = InputMonitorBufferRouter.route(
                        input: inList,
                        output: outList,
                        layout: layout,
                        parameters: params,
                        gainSmoother: &smoother
                    )
                    #expect(result.routedFrames == frames)
                    outSamples = extract()[0]
                }
            }
            assertArraysApproximatelyEqual(outSamples, expected34Interleaved, tolerance: 1e-6)
        }

        // 2. Interleaved 4ch -> Non-interleaved 2ch
        do {
            var smoother = InputMonitorGainSmoother(initialGain: 1.0, sampleRate: 48_000)
            let layout = InputMonitorLayout(
                inputBufferOffset: 0,
                inputBufferCount: 1,
                inputIsNonInterleaved: false,
                inputChannelCount: 4,
                outputBufferCount: 2,
                outputIsNonInterleaved: true,
                outputChannelCount: 2
            )
            var outLeft = [Float](repeating: 1.0, count: frames)
            var outRight = [Float](repeating: 1.0, count: frames)
            withInputBufferList(buffers: [(channels: 4, samples: interleaved4Ch)]) { inList in
                withMutableOutputBufferList(
                    buffers: [(channels: 1, samples: outLeft), (channels: 1, samples: outRight)]
                ) { outList, extract in
                    InputMonitorBufferRouter.route(
                        input: inList,
                        output: outList,
                        layout: layout,
                        parameters: params,
                        gainSmoother: &smoother
                    )
                    let outputs = extract()
                    outLeft = outputs[0]
                    outRight = outputs[1]
                }
            }
            assertArraysApproximatelyEqual(outLeft, ch3, tolerance: 1e-6)
            assertArraysApproximatelyEqual(outRight, ch4, tolerance: 1e-6)
        }

        // 3. Non-interleaved 4ch -> Interleaved 2ch
        do {
            var smoother = InputMonitorGainSmoother(initialGain: 1.0, sampleRate: 48_000)
            let layout = InputMonitorLayout(
                inputBufferOffset: 0,
                inputBufferCount: 4,
                inputIsNonInterleaved: true,
                inputChannelCount: 4,
                outputBufferCount: 1,
                outputIsNonInterleaved: false,
                outputChannelCount: 2
            )
            var outSamples = [Float](repeating: 1.0, count: frames * 2)
            withInputBufferList(
                buffers: [
                    (channels: 1, samples: ch1),
                    (channels: 1, samples: ch2),
                    (channels: 1, samples: ch3),
                    (channels: 1, samples: ch4),
                ]
            ) { inList in
                withMutableOutputBufferList(buffers: [(channels: 2, samples: outSamples)]) { outList, extract in
                    InputMonitorBufferRouter.route(
                        input: inList,
                        output: outList,
                        layout: layout,
                        parameters: params,
                        gainSmoother: &smoother
                    )
                    outSamples = extract()[0]
                }
            }
            assertArraysApproximatelyEqual(outSamples, expected34Interleaved, tolerance: 1e-6)
        }

        // 4. Multi-stream (two 2ch interleaved buffers) -> Non-interleaved 4ch (unused ch 3-4 zeroed)
        do {
            var smoother = InputMonitorGainSmoother(initialGain: 1.0, sampleRate: 48_000)
            let layout = InputMonitorLayout(
                inputBufferOffset: 0,
                inputBufferCount: 2,
                inputIsNonInterleaved: false,
                inputChannelCount: 4,
                outputBufferCount: 4,
                outputIsNonInterleaved: true,
                outputChannelCount: 4
            )
            let stream1 = interleave(channels: [ch1, ch2])
            let stream2 = interleave(channels: [ch3, ch4])
            var outputs: [[Float]] = []
            withInputBufferList(
                buffers: [
                    (channels: 2, samples: stream1),
                    (channels: 2, samples: stream2),
                ]
            ) { inList in
                withMutableOutputBufferList(
                    buffers: [
                        (channels: 1, samples: [Float](repeating: 5.0, count: frames)),
                        (channels: 1, samples: [Float](repeating: 5.0, count: frames)),
                        (channels: 1, samples: [Float](repeating: 5.0, count: frames)),
                        (channels: 1, samples: [Float](repeating: 5.0, count: frames)),
                    ]
                ) { outList, extract in
                    InputMonitorBufferRouter.route(
                        input: inList,
                        output: outList,
                        layout: layout,
                        parameters: params,
                        gainSmoother: &smoother
                    )
                    outputs = extract()
                }
            }
            assertArraysApproximatelyEqual(outputs[0], ch3, tolerance: 1e-6)
            assertArraysApproximatelyEqual(outputs[1], ch4, tolerance: 1e-6)
            #expect(outputs[2] == [Float](repeating: 0.0, count: frames))
            #expect(outputs[3] == [Float](repeating: 0.0, count: frames))
        }
    }

    @Test("Out-of-range routing safely falls back, mono output downmixes, and unused channels/offsets are respected")
    func fallbackDownmixOffsetsAndUnusedChannels() {
        // 1. Out-of-range channel (Ch 4 Mono) on 1ch mono input falls back to Ch 1 Mono -> stereo output
        do {
            let input: [Float] = [0.25, -0.5, 0.75, -0.25]
            var output = [Float](repeating: 9.0, count: 16)
            var smoother = InputMonitorGainSmoother(initialGain: 1.0, sampleRate: 48_000)
            let layout = InputMonitorLayout(
                inputBufferOffset: 0,
                inputBufferCount: 1,
                inputIsNonInterleaved: false,
                inputChannelCount: 1,
                outputBufferCount: 1,
                outputIsNonInterleaved: false,
                outputChannelCount: 4
            )
            let outOfRangeParams = InputMonitorParameters(gain: 1.0, channelRouting: .mono(channelIndex: 3))
            withInputBufferList(buffers: [(channels: 1, samples: input)]) { inList in
                withMutableOutputBufferList(buffers: [(channels: 4, samples: output)]) { outList, extract in
                    let result = InputMonitorBufferRouter.route(
                        input: inList,
                        output: outList,
                        layout: layout,
                        parameters: outOfRangeParams,
                        gainSmoother: &smoother
                    )
                    #expect(result.routedFrames == 4)
                    output = extract()[0]
                }
            }
            #expect(
                output == [
                    0.25, 0.25, 0.0, 0.0,
                    -0.5, -0.5, 0.0, 0.0,
                    0.75, 0.75, 0.0, 0.0,
                    -0.25, -0.25, 0.0, 0.0,
                ]
            )
        }

        // 2. Out-of-range stereo pair (Ch 3-4) on 2ch input falls back to Ch 1-2 Stereo and downmixes to 1ch mono output
        do {
            let stereoIn: [Float] = [0.2, 0.6, -0.4, 0.4, 0.8, 0.0]
            var monoOut = [Float](repeating: 9.0, count: 3)
            var smoother = InputMonitorGainSmoother(initialGain: 1.0, sampleRate: 48_000)
            let layout = InputMonitorLayout(
                inputBufferOffset: 0,
                inputBufferCount: 1,
                inputIsNonInterleaved: false,
                inputChannelCount: 2,
                outputBufferCount: 1,
                outputIsNonInterleaved: false,
                outputChannelCount: 1
            )
            let outOfRangeStereo = InputMonitorParameters(
                gain: 1.0,
                channelRouting: .stereo(leftChannelIndex: 2, rightChannelIndex: 3)
            )
            withInputBufferList(buffers: [(channels: 2, samples: stereoIn)]) { inList in
                withMutableOutputBufferList(buffers: [(channels: 1, samples: monoOut)]) { outList, extract in
                    InputMonitorBufferRouter.route(
                        input: inList,
                        output: outList,
                        layout: layout,
                        parameters: outOfRangeStereo,
                        gainSmoother: &smoother
                    )
                    monoOut = extract()[0]
                }
            }
            assertArraysApproximatelyEqual(monoOut, [0.4, 0.0, 0.4], tolerance: 1e-6)
        }

        // 3. Aggregate inputBufferOffset skips leading output-device mic buffer and zeros non-target output buffer
        do {
            let ignoredMic: [Float] = [9.0, 9.0, 9.0, 9.0]
            let guitarInput: [Float] = [0.3, -0.6]
            var outputTargetBuffer = [Float](repeating: 1.0, count: 4)
            var unusedInputDeviceOutBuffer = [Float](repeating: 7.0, count: 4)
            var smoother = InputMonitorGainSmoother(initialGain: 1.0, sampleRate: 48_000)
            let layout = InputMonitorLayout(
                inputBufferOffset: 1,
                inputBufferCount: 1,
                inputIsNonInterleaved: false,
                inputChannelCount: 1,
                outputBufferOffset: 0,
                outputBufferCount: 1,
                outputIsNonInterleaved: false,
                outputChannelCount: 2
            )
            withInputBufferList(
                buffers: [(channels: 2, samples: ignoredMic), (channels: 1, samples: guitarInput)]
            ) { inList in
                withMutableOutputBufferList(
                    buffers: [
                        (channels: 2, samples: outputTargetBuffer),
                        (channels: 2, samples: unusedInputDeviceOutBuffer),
                    ]
                ) { outList, extract in
                    InputMonitorBufferRouter.route(
                        input: inList,
                        output: outList,
                        layout: layout,
                        parameters: InputMonitorParameters(gain: 1.0, channelRouting: .ch1Mono),
                        gainSmoother: &smoother
                    )
                    let outputs = extract()
                    outputTargetBuffer = outputs[0]
                    unusedInputDeviceOutBuffer = outputs[1]
                }
            }
            assertArraysApproximatelyEqual(outputTargetBuffer, [0.3, 0.3, -0.6, -0.6], tolerance: 1e-6)
            #expect(unusedInputDeviceOutBuffer == [0.0, 0.0, 0.0, 0.0])
        }

        // 4. Shorter input zeroes trailing output frames; nil input and non-finite samples stay safe
        do {
            let shortWithNaN: [Float] = [0.5, .nan]
            var output = [Float](repeating: 3.0, count: 8)
            var smoother = InputMonitorGainSmoother(initialGain: 1.0, sampleRate: 48_000)
            let layout = InputMonitorLayout(
                inputBufferOffset: 0,
                inputBufferCount: 1,
                inputIsNonInterleaved: false,
                inputChannelCount: 1,
                outputBufferCount: 1,
                outputIsNonInterleaved: false,
                outputChannelCount: 2
            )
            withInputBufferList(buffers: [(channels: 1, samples: shortWithNaN)]) { inList in
                withMutableOutputBufferList(buffers: [(channels: 2, samples: output)]) { outList, extract in
                    let result = InputMonitorBufferRouter.route(
                        input: inList,
                        output: outList,
                        layout: layout,
                        parameters: InputMonitorParameters(gain: 1.0, channelRouting: .ch1Mono),
                        gainSmoother: &smoother
                    )
                    #expect(result.routedFrames == 2)
                    #expect(result.levelSnapshot.peak == 0.5)
                    output = extract()[0]
                }
            }
            #expect(output == [0.5, 0.5, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0])

            output = [Float](repeating: 2.0, count: 4)
            withMutableOutputBufferList(buffers: [(channels: 2, samples: output)]) { outList, extract in
                let result = InputMonitorBufferRouter.route(
                    input: nil,
                    output: outList,
                    layout: layout,
                    parameters: InputMonitorParameters(),
                    gainSmoother: &smoother
                )
                #expect(result == .empty)
                output = extract()[0]
            }
            #expect(output == [0.0, 0.0, 0.0, 0.0])
        }
    }

    // MARK: - 1-Pole Gain Smoothing Continuity & Convergence

    @Test("1-pole gain smoother eliminates zipper steps and converges cleanly on step up and mute down")
    func gainSmoothingContinuityAndConvergence() {
        let sampleRate = 48_000.0
        let totalFrames = 4096  // ~85 ms (> 17 time constants at tau = 5 ms)
        let dcInput = [Float](repeating: 1.0, count: totalFrames)
        let layout = InputMonitorLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelCount: 1,
            outputBufferCount: 1,
            outputIsNonInterleaved: false,
            outputChannelCount: 2
        )

        // Step up from 0.0 -> 1.0
        var smoother = InputMonitorGainSmoother(
            initialGain: 0.0,
            sampleRate: sampleRate,
            timeConstantSeconds: 0.005
        )
        var stepUpOut = [Float](repeating: 0.0, count: totalFrames * 2)
        withInputBufferList(buffers: [(channels: 1, samples: dcInput)]) { inList in
            withMutableOutputBufferList(buffers: [(channels: 2, samples: stepUpOut)]) { outList, extract in
                let result = InputMonitorBufferRouter.route(
                    input: inList,
                    output: outList,
                    layout: layout,
                    parameters: InputMonitorParameters(gain: 1.0, channelRouting: .ch1Mono),
                    gainSmoother: &smoother
                )
                #expect(result.routedFrames == totalFrames)
                stepUpOut = extract()[0]
            }
        }

        // First sample must not jump directly to 1.0; adjacent steps must stay bounded by alpha.
        let alpha = smoother.smoothingCoefficient
        #expect(stepUpOut[0] > 0.0)
        #expect(stepUpOut[0] < 0.05)

        var maxStep: Float = 0
        for frame in 1..<totalFrames {
            let prev = stepUpOut[(frame - 1) * 2]
            let curr = stepUpOut[frame * 2]
            #expect(curr >= prev)
            #expect(curr == stepUpOut[frame * 2 + 1])  // L and R share identical smoothed gain
            maxStep = max(maxStep, curr - prev)
        }
        #expect(maxStep <= alpha + 1e-5)
        // Converged to exact target 1.0 by the end of the buffer.
        #expect(abs(stepUpOut[(totalFrames - 1) * 2] - 1.0) <= 1e-6)
        #expect(smoother.currentGain == 1.0)

        // Mute down from 1.0 -> 0.0
        var muteOut = [Float](repeating: 1.0, count: totalFrames * 2)
        withInputBufferList(buffers: [(channels: 1, samples: dcInput)]) { inList in
            withMutableOutputBufferList(buffers: [(channels: 2, samples: muteOut)]) { outList, extract in
                let result = InputMonitorBufferRouter.route(
                    input: inList,
                    output: outList,
                    layout: layout,
                    parameters: InputMonitorParameters(gain: 1.0, channelRouting: .ch1Mono, isMuted: true),
                    gainSmoother: &smoother
                )
                // Pre-gain input level meter still observes full 1.0 DC signal even when muted.
                #expect(abs(result.levelSnapshot.peak - 1.0) < 1e-6)
                #expect(abs(result.levelSnapshot.rms - 1.0) < 1e-6)
                #expect(result.levelSnapshot.isClipping)
                muteOut = extract()[0]
            }
        }

        #expect(muteOut[0] < 1.0)
        #expect(muteOut[0] > 0.95)
        for frame in 1..<totalFrames {
            #expect(muteOut[frame * 2] <= muteOut[(frame - 1) * 2])
        }
        #expect(muteOut[(totalFrames - 1) * 2] == 0.0)
        #expect(smoother.currentGain == 0.0)

        // Reset helper and invalid sampleRate fallback
        smoother.reset(to: 1.5)
        #expect(smoother.currentGain == 1.5)
        #expect(InputMonitorGainSmoother.coefficient(sampleRate: 0, timeConstantSeconds: 0.005) == 1.0)
        #expect(InputMonitorGainSmoother.coefficient(sampleRate: 48_000, timeConstantSeconds: 0) == 1.0)
    }

    // MARK: - Peak / RMS / Clipping Measurement Accuracy

    @Test("Measures pre-gain peak, RMS, and clipping accurately for synthetic sine waves in stereo and mono")
    func peakRMSAndClippingMeasurementAccuracy() {
        let frames = 4800  // Exact integer number of cycles at 48 kHz for 500 Hz (50 cycles) and 1000 Hz (100 cycles)
        let leftAmp: Float = 0.5
        let rightAmp: Float = 0.25
        let leftSine = makeSineWave(frames: frames, frequencyHz: 500, sampleRate: 48_000, amplitude: leftAmp)
        let rightSine = makeSineWave(frames: frames, frequencyHz: 1000, sampleRate: 48_000, amplitude: rightAmp)

        let layout = InputMonitorLayout(
            inputBufferOffset: 0,
            inputBufferCount: 2,
            inputIsNonInterleaved: true,
            inputChannelCount: 2,
            outputBufferCount: 2,
            outputIsNonInterleaved: true,
            outputChannelCount: 2
        )

        // Monitor gain set to 0.1 so we also verify metering is strictly pre-gain.
        var smoother = InputMonitorGainSmoother(initialGain: 0.1, sampleRate: 48_000)
        var levelResult = InputMonitorRoutingResult.empty
        withInputBufferList(buffers: [(channels: 1, samples: leftSine), (channels: 1, samples: rightSine)]) { inList in
            withMutableOutputBufferList(
                buffers: [
                    (channels: 1, samples: [Float](repeating: 0, count: frames)),
                    (channels: 1, samples: [Float](repeating: 0, count: frames)),
                ]
            ) { outList, _ in
                levelResult = InputMonitorBufferRouter.route(
                    input: inList,
                    output: outList,
                    layout: layout,
                    parameters: InputMonitorParameters(gain: 0.1, channelRouting: .ch1And2Stereo),
                    gainSmoother: &smoother
                )
            }
        }

        let snapshot = levelResult.levelSnapshot
        #expect(snapshot.frameCount == frames)
        #expect(abs(snapshot.leftPeak - leftAmp) < 1e-3)
        #expect(abs(snapshot.rightPeak - rightAmp) < 1e-3)
        #expect(abs(snapshot.leftRMS - leftAmp / sqrt(2.0)) < 1e-3)
        #expect(abs(snapshot.rightRMS - rightAmp / sqrt(2.0)) < 1e-3)
        #expect(!snapshot.isClipping)

        // Inject a full-scale clipping peak on right channel and verify clipping detection + atomic publication.
        var clippedRight = rightSine
        clippedRight[100] = -1.02
        let levelBox = InputMonitorLevelBox()
        withInputBufferList(buffers: [(channels: 1, samples: leftSine), (channels: 1, samples: clippedRight)]) {
            inList in
            withMutableOutputBufferList(
                buffers: [
                    (channels: 1, samples: [Float](repeating: 0, count: frames)),
                    (channels: 1, samples: [Float](repeating: 0, count: frames)),
                ]
            ) { outList, _ in
                let result = InputMonitorBufferRouter.route(
                    input: inList,
                    output: outList,
                    layout: layout,
                    parameters: InputMonitorParameters(gain: 0.1, channelRouting: .ch1And2Stereo),
                    gainSmoother: &smoother
                )
                InputMonitorLevelBox.storeRealtime(result.levelSnapshot, into: levelBox.pointer)
            }
        }

        let published = levelBox.tryLoad()
        #expect(published?.isClipping == true)
        #expect(abs((published?.rightPeak ?? 0) - 1.02) < 1e-5)
        #expect(abs((published?.peak ?? 0) - 1.02) < 1e-5)
    }

    @Test("Routes mono input to 1-channel mono output with smoothing, NaN sanitization, and clipping telemetry")
    func monoInputToSingleChannelMonoOutput() {
        let inputSamples: [Float] = [0.5, .nan, 1.05, -0.25]
        let layout = InputMonitorLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelCount: 1,
            outputBufferOffset: 0,
            outputBufferCount: 1,
            outputIsNonInterleaved: false,
            outputChannelCount: 1
        )
        var smoother = InputMonitorGainSmoother(initialGain: 0.5, sampleRate: 48_000, timeConstantSeconds: 0)
        var outputSamples = [Float](repeating: 9.0, count: 4)
        var result = InputMonitorRoutingResult.empty

        withInputBufferList(buffers: [(channels: 1, samples: inputSamples)]) { inList in
            withMutableOutputBufferList(buffers: [(channels: 1, samples: outputSamples)]) { outList, extract in
                result = InputMonitorBufferRouter.route(
                    input: inList,
                    output: outList,
                    layout: layout,
                    parameters: InputMonitorParameters(gain: 0.5, channelRouting: .ch1Mono),
                    gainSmoother: &smoother
                )
                outputSamples = extract()[0]
            }
        }

        #expect(result.routedFrames == 4)
        #expect(result.levelSnapshot.isClipping)
        #expect(abs(result.levelSnapshot.leftPeak - 1.05) < 1e-5)
        #expect(abs(outputSamples[0] - 0.25) < 1e-5)
        #expect(outputSamples[1] == 0.0)
        #expect(abs(outputSamples[2] - 0.525) < 1e-5)
        #expect(abs(outputSamples[3] - (-0.125)) < 1e-5)
    }

    @Test("InputMonitorLayout resolves multi-stream output offsets, fallbacks, and rejects invalid formats")
    func layoutOutputOffsetsFallbacksAndFormatRejections() throws {
        let stereoInterleaved = makeFloat32ASBD(channels: 2, nonInterleaved: false)
        let stereoPlanar = makeFloat32ASBD(channels: 2, nonInterleaved: true)

        // Custom output counts + aggregate output leading offset, trailing fallback, and zero fallback.
        let leadingOut = try InputMonitorLayout.resolve(
            inputFormat: stereoPlanar,
            outputFormat: stereoPlanar,
            leadingInputBufferCount: 3,
            inputDeviceBufferChannelCounts: [1, 1],
            aggregateInputBufferChannelCounts: [1, 1, 1],  // count < 3 + 2, >= 2 -> trailing offset 1
            leadingOutputBufferCount: 1,
            outputDeviceBufferChannelCounts: [1, 1],
            aggregateOutputBufferChannelCounts: [1, 1, 1]
        )
        #expect(leadingOut.inputBufferOffset == 1)
        #expect(leadingOut.outputBufferOffset == 1)

        let trailingOut = try InputMonitorLayout.resolve(
            inputFormat: stereoPlanar,
            outputFormat: stereoPlanar,
            leadingInputBufferCount: 2,
            inputDeviceBufferChannelCounts: [1, 1],
            aggregateInputBufferChannelCounts: [1],  // count < 2 -> offset 0
            leadingOutputBufferCount: 3,
            outputDeviceBufferChannelCounts: [1, 1],
            aggregateOutputBufferChannelCounts: [1, 1, 1]  // trailing offset 1
        )
        #expect(trailingOut.inputBufferOffset == 0)
        #expect(trailingOut.outputBufferOffset == 1)

        let zeroFallbackOut = try InputMonitorLayout.resolve(
            inputFormat: stereoInterleaved,
            outputFormat: stereoPlanar,
            aggregateInputBufferChannelCounts: [2],
            leadingOutputBufferCount: 2,
            outputDeviceBufferChannelCounts: [1, 1],
            aggregateOutputBufferChannelCounts: [1]  // count < 2 -> offset 0
        )
        #expect(zeroFallbackOut.outputBufferOffset == 0)

        // Zero-channel custom input/output counts rejected.
        #expect(throws: AudioCaptureError.self) {
            _ = try InputMonitorLayout.resolve(
                inputFormat: stereoInterleaved,
                outputFormat: stereoInterleaved,
                inputDeviceBufferChannelCounts: [0, 0],
                aggregateInputBufferChannelCounts: [2]
            )
        }
        #expect(throws: AudioCaptureError.self) {
            _ = try InputMonitorLayout.resolve(
                inputFormat: stereoInterleaved,
                outputFormat: stereoInterleaved,
                aggregateInputBufferChannelCounts: [2],
                outputDeviceBufferChannelCounts: [0]
            )
        }

        // Non-PCM and 0-channel ASBD rejected.
        var nonPCM = stereoInterleaved
        nonPCM.mFormatID = kAudioFormatMPEG4AAC
        #expect(throws: AudioCaptureError.self) {
            _ = try InputMonitorLayout.resolve(
                inputFormat: nonPCM,
                outputFormat: stereoInterleaved,
                aggregateInputBufferChannelCounts: [2]
            )
        }
        var zeroCh = stereoInterleaved
        zeroCh.mChannelsPerFrame = 0
        #expect(throws: AudioCaptureError.self) {
            _ = try InputMonitorLayout.resolve(
                inputFormat: stereoInterleaved,
                outputFormat: zeroCh,
                aggregateInputBufferChannelCounts: [2]
            )
        }
    }

    @Test("Handles nil output, out-of-range offsets, and nil mData buffers without crashing")
    func boundaryGuardReturnsEmptySafely() {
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
        var smoother = InputMonitorGainSmoother(initialGain: 1.0, sampleRate: 48_000)

        #expect(
            InputMonitorBufferRouter.route(
                input: nil,
                output: nil,
                layout: layout,
                parameters: InputMonitorParameters(),
                gainSmoother: &smoother
            ) == .empty
        )

        // Out-of-range output offset zeroes output and returns empty.
        let badOutputOffset = InputMonitorLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelCount: 2,
            outputBufferOffset: 4,
            outputBufferCount: 1,
            outputIsNonInterleaved: false,
            outputChannelCount: 2
        )
        withInputBufferList(buffers: [(channels: 2, samples: [0.5, -0.5])]) { inList in
            withMutableOutputBufferList(buffers: [(channels: 2, samples: [9.0, 9.0])]) { outList, extract in
                let result = InputMonitorBufferRouter.route(
                    input: inList,
                    output: outList,
                    layout: badOutputOffset,
                    parameters: InputMonitorParameters(),
                    gainSmoother: &smoother
                )
                #expect(result == .empty)
                #expect(extract()[0] == [0.0, 0.0])
            }
        }

        // Nil mData in input/output returns empty safely.
        var emptyIn = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 0, mData: nil)
        )
        var emptyOut = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 0, mData: nil)
        )
        withUnsafePointer(to: &emptyIn) { inPtr in
            withUnsafeMutablePointer(to: &emptyOut) { outPtr in
                let result = InputMonitorBufferRouter.route(
                    input: inPtr,
                    output: outPtr,
                    layout: layout,
                    parameters: InputMonitorParameters(),
                    gainSmoother: &smoother
                )
                #expect(result == .empty)
            }
        }
    }
}

// MARK: - Synthetic Signal & AudioBufferList Test Helpers

private func makeFloat32ASBD(channels: UInt32, nonInterleaved: Bool) -> AudioStreamBasicDescription {
    let flags: AudioFormatFlags =
        nonInterleaved
        ? (kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved)
        : (kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked)
    let bytesPerFrame: UInt32 = nonInterleaved ? 4 : (4 * channels)
    return AudioStreamBasicDescription(
        mSampleRate: 48_000,
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: flags,
        mBytesPerPacket: bytesPerFrame,
        mFramesPerPacket: 1,
        mBytesPerFrame: bytesPerFrame,
        mChannelsPerFrame: channels,
        mBitsPerChannel: 32,
        mReserved: 0
    )
}

private func makeSineWave(
    frames: Int,
    frequencyHz: Double,
    sampleRate: Double = 48_000.0,
    amplitude: Float
) -> [Float] {
    (0..<frames).map { frame in
        let phase = 2.0 * Double.pi * frequencyHz * Double(frame) / sampleRate
        return amplitude * Float(sin(phase))
    }
}

private func interleave(channels: [[Float]]) -> [Float] {
    guard let frameCount = channels.first?.count else {
        return []
    }
    let channelCount = channels.count
    var result = [Float](repeating: 0, count: frameCount * channelCount)
    for frame in 0..<frameCount {
        for ch in 0..<channelCount {
            result[frame * channelCount + ch] = channels[ch][frame]
        }
    }
    return result
}

private func assertArraysApproximatelyEqual(
    _ lhs: [Float],
    _ rhs: [Float],
    tolerance: Float
) {
    #expect(lhs.count == rhs.count)
    for (a, b) in zip(lhs, rhs) {
        #expect(abs(a - b) <= tolerance)
    }
}

private func withInputBufferList(
    buffers: [(channels: UInt32, samples: [Float])],
    body: (UnsafePointer<AudioBufferList>) -> Void
) {
    withMutableOutputBufferList(buffers: buffers) { mutablePointer, _ in
        body(UnsafePointer(mutablePointer))
    }
}

private func withMutableOutputBufferList(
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
