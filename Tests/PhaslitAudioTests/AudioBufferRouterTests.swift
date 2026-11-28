import CoreAudio
import Foundation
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
