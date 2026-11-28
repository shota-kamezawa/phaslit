import CoreAudio
import Foundation
import PhaslitDSP
import Testing
@testable import PhaslitAudio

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
