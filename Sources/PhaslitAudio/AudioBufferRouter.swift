import CoreAudio
import Foundation

/// Pre-computed, POD buffer layout used by the real-time audio IO callback.
///
/// Contains only value types so it can be read on the real-time audio thread with zero
/// heap allocations, locks, or Swift ARC traffic.
public struct PassthroughLayout: Equatable, Sendable {
    /// Starting buffer index in `inInputData` where the Process Tap audio begins.
    ///
    /// When the output sub-device also exposes hardware input channels (e.g., an audio interface
    /// with microphones), those buffers precede the tap's input buffers.
    public let inputBufferOffset: Int
    /// Number of `AudioBuffer` entries belonging to the tap (1 for interleaved, N for non-interleaved).
    public let inputBufferCount: Int
    /// Whether the tap input stream is non-interleaved (planar).
    public let inputIsNonInterleaved: Bool
    /// Number of channels per frame in the tap input stream.
    public let inputChannelsPerFrame: Int
    /// Whether the output stream is non-interleaved (planar).
    public let outputIsNonInterleaved: Bool
    /// Number of channels per frame in the output stream.
    public let outputChannelsPerFrame: Int

    public init(
        inputBufferOffset: Int,
        inputBufferCount: Int,
        inputIsNonInterleaved: Bool,
        inputChannelsPerFrame: Int,
        outputIsNonInterleaved: Bool,
        outputChannelsPerFrame: Int
    ) {
        self.inputBufferOffset = inputBufferOffset
        self.inputBufferCount = inputBufferCount
        self.inputIsNonInterleaved = inputIsNonInterleaved
        self.inputChannelsPerFrame = inputChannelsPerFrame
        self.outputIsNonInterleaved = outputIsNonInterleaved
        self.outputChannelsPerFrame = outputChannelsPerFrame
    }

    /// Resolves a `PassthroughLayout` from stream formats and buffer configurations.
    public static func resolve(
        tapFormat: AudioStreamBasicDescription,
        outputFormat: AudioStreamBasicDescription,
        outputDeviceInputBufferCount: Int,
        aggregateInputBufferChannelCounts: [Int]
    ) throws -> PassthroughLayout {
        try validateFloat32PCM(tapFormat, role: "Tap input")
        try validateFloat32PCM(outputFormat, role: "Output device")

        let inputIsNonInterleaved = (tapFormat.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let inputChannels = Int(tapFormat.mChannelsPerFrame)
        let tapBufferCount = inputIsNonInterleaved ? inputChannels : 1

        let outputIsNonInterleaved = (outputFormat.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let outputChannels = Int(outputFormat.mChannelsPerFrame)

        let offset: Int
        if aggregateInputBufferChannelCounts.count >= outputDeviceInputBufferCount + tapBufferCount {
            offset = outputDeviceInputBufferCount
        } else if aggregateInputBufferChannelCounts.count >= tapBufferCount {
            offset = aggregateInputBufferChannelCounts.count - tapBufferCount
        } else {
            offset = 0
        }

        return PassthroughLayout(
            inputBufferOffset: offset,
            inputBufferCount: tapBufferCount,
            inputIsNonInterleaved: inputIsNonInterleaved,
            inputChannelsPerFrame: inputChannels,
            outputIsNonInterleaved: outputIsNonInterleaved,
            outputChannelsPerFrame: outputChannels
        )
    }

    private static func validateFloat32PCM(
        _ format: AudioStreamBasicDescription,
        role: String
    ) throws {
        guard format.mFormatID == kAudioFormatLinearPCM else {
            throw AudioCaptureError.unsupportedAudioFormat(
                description: "\(role) is not Linear PCM (formatID: \(format.mFormatID))"
            )
        }
        let isFloat = (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        guard isFloat, format.mBitsPerChannel == 32 else {
            throw AudioCaptureError.unsupportedAudioFormat(
                description: "\(role) must be 32-bit Float PCM (bits: \(format.mBitsPerChannel))"
            )
        }
        guard format.mChannelsPerFrame >= 1 else {
            throw AudioCaptureError.unsupportedAudioFormat(
                description: "\(role) has 0 channels"
            )
        }
    }
}

/// Real-time safe stereo passthrough router operating directly on Core Audio `AudioBufferList`s.
///
/// All methods are allocation-free, lock-free, and safe to call from a Core Audio IOProc thread.
public enum AudioBufferRouter {
    /// Copies audio samples from the Process Tap portion of `input` into the first stereo pair
    /// (or mono channel) of `output`, zero-filling all unused output channels and trailing frames.
    public static func routePassthrough(
        input: UnsafePointer<AudioBufferList>?,
        output: UnsafeMutablePointer<AudioBufferList>?,
        layout: PassthroughLayout
    ) {
        guard let output else {
            return
        }

        let outputBuffers = UnsafeMutableAudioBufferListPointer(output)
        zeroOutputBuffers(outputBuffers)

        guard let input, outputBuffers.count > 0 else {
            return
        }

        let inputBuffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard layout.inputBufferOffset >= 0,
            layout.inputBufferOffset + layout.inputBufferCount <= inputBuffers.count
        else {
            return
        }

        let floatSize = MemoryLayout<Float>.size

        if layout.inputIsNonInterleaved {
            routeFromNonInterleavedInput(
                inputBuffers: inputBuffers,
                outputBuffers: outputBuffers,
                layout: layout,
                floatSize: floatSize
            )
        } else {
            routeFromInterleavedInput(
                inputBuffers: inputBuffers,
                outputBuffers: outputBuffers,
                layout: layout,
                floatSize: floatSize
            )
        }
    }

    // MARK: - Private Real-Time Helpers

    private static func zeroOutputBuffers(_ outputBuffers: UnsafeMutableAudioBufferListPointer) {
        for index in 0..<outputBuffers.count {
            let buffer = outputBuffers[index]
            if let data = buffer.mData, buffer.mDataByteSize > 0 {
                memset(data, 0, Int(buffer.mDataByteSize))
            }
        }
    }

    private static func routeFromInterleavedInput(
        inputBuffers: UnsafeMutableAudioBufferListPointer,
        outputBuffers: UnsafeMutableAudioBufferListPointer,
        layout: PassthroughLayout,
        floatSize: Int
    ) {
        let inBuffer = inputBuffers[layout.inputBufferOffset]
        guard let inRawData = inBuffer.mData else {
            return
        }
        let inChannels = max(1, Int(inBuffer.mNumberChannels))
        let inFrames = Int(inBuffer.mDataByteSize) / (floatSize * inChannels)
        guard inFrames > 0 else {
            return
        }
        let inSamples = inRawData.assumingMemoryBound(to: Float.self)

        if layout.outputIsNonInterleaved {
            guard let outLeftRaw = outputBuffers[0].mData else {
                return
            }
            let outLeftFrames = Int(outputBuffers[0].mDataByteSize) / floatSize
            let outLeft = outLeftRaw.assumingMemoryBound(to: Float.self)

            if outputBuffers.count >= 2, let outRightRaw = outputBuffers[1].mData {
                let outRightFrames = Int(outputBuffers[1].mDataByteSize) / floatSize
                let frameCount = min(inFrames, min(outLeftFrames, outRightFrames))
                let outRight = outRightRaw.assumingMemoryBound(to: Float.self)

                if inChannels >= 2 {
                    for frame in 0..<frameCount {
                        let base = frame * inChannels
                        outLeft[frame] = inSamples[base]
                        outRight[frame] = inSamples[base + 1]
                    }
                } else {
                    for frame in 0..<frameCount {
                        let sample = inSamples[frame]
                        outLeft[frame] = sample
                        outRight[frame] = sample
                    }
                }
            } else {
                let frameCount = min(inFrames, outLeftFrames)
                if inChannels >= 2 {
                    for frame in 0..<frameCount {
                        let base = frame * inChannels
                        outLeft[frame] = (inSamples[base] + inSamples[base + 1]) * 0.5
                    }
                } else {
                    memcpy(outLeft, inSamples, frameCount * floatSize)
                }
            }
        } else {
            let outBuffer = outputBuffers[0]
            guard let outRawData = outBuffer.mData else {
                return
            }
            let outChannels = max(1, Int(outBuffer.mNumberChannels))
            let outFrames = Int(outBuffer.mDataByteSize) / (floatSize * outChannels)
            let frameCount = min(inFrames, outFrames)
            guard frameCount > 0 else {
                return
            }
            let outSamples = outRawData.assumingMemoryBound(to: Float.self)

            if inChannels == 2, outChannels == 2 {
                memcpy(outSamples, inSamples, frameCount * 2 * floatSize)
            } else if inChannels >= 2, outChannels >= 2 {
                for frame in 0..<frameCount {
                    let inBase = frame * inChannels
                    let outBase = frame * outChannels
                    outSamples[outBase] = inSamples[inBase]
                    outSamples[outBase + 1] = inSamples[inBase + 1]
                }
            } else if inChannels == 1, outChannels >= 2 {
                for frame in 0..<frameCount {
                    let sample = inSamples[frame]
                    let outBase = frame * outChannels
                    outSamples[outBase] = sample
                    outSamples[outBase + 1] = sample
                }
            } else if inChannels >= 2, outChannels == 1 {
                for frame in 0..<frameCount {
                    let inBase = frame * inChannels
                    outSamples[frame] = (inSamples[inBase] + inSamples[inBase + 1]) * 0.5
                }
            } else {
                memcpy(outSamples, inSamples, frameCount * floatSize)
            }
        }
    }

    private static func routeFromNonInterleavedInput(
        inputBuffers: UnsafeMutableAudioBufferListPointer,
        outputBuffers: UnsafeMutableAudioBufferListPointer,
        layout: PassthroughLayout,
        floatSize: Int
    ) {
        let leftBuffer = inputBuffers[layout.inputBufferOffset]
        guard let inLeftRaw = leftBuffer.mData else {
            return
        }
        let inLeftFrames = Int(leftBuffer.mDataByteSize) / floatSize
        guard inLeftFrames > 0 else {
            return
        }
        let inLeft = inLeftRaw.assumingMemoryBound(to: Float.self)

        let hasRightInput = layout.inputBufferCount >= 2
        let inRightRaw: UnsafeMutableRawPointer? =
            hasRightInput ? inputBuffers[layout.inputBufferOffset + 1].mData : nil
        let inRightFrames =
            hasRightInput ? Int(inputBuffers[layout.inputBufferOffset + 1].mDataByteSize) / floatSize : inLeftFrames
        let inFrames = min(inLeftFrames, inRightFrames)
        guard inFrames > 0 else {
            return
        }

        if layout.outputIsNonInterleaved {
            guard let outLeftRaw = outputBuffers[0].mData else {
                return
            }
            let outLeftFrames = Int(outputBuffers[0].mDataByteSize) / floatSize
            let outLeft = outLeftRaw.assumingMemoryBound(to: Float.self)

            if outputBuffers.count >= 2, let outRightRaw = outputBuffers[1].mData {
                let outRightFrames = Int(outputBuffers[1].mDataByteSize) / floatSize
                let frameCount = min(inFrames, min(outLeftFrames, outRightFrames))
                let outRight = outRightRaw.assumingMemoryBound(to: Float.self)

                memcpy(outLeft, inLeft, frameCount * floatSize)
                if let inRightRaw {
                    let inRight = inRightRaw.assumingMemoryBound(to: Float.self)
                    memcpy(outRight, inRight, frameCount * floatSize)
                } else {
                    memcpy(outRight, inLeft, frameCount * floatSize)
                }
            } else {
                let frameCount = min(inFrames, outLeftFrames)
                if let inRightRaw {
                    let inRight = inRightRaw.assumingMemoryBound(to: Float.self)
                    for frame in 0..<frameCount {
                        outLeft[frame] = (inLeft[frame] + inRight[frame]) * 0.5
                    }
                } else {
                    memcpy(outLeft, inLeft, frameCount * floatSize)
                }
            }
        } else {
            let outBuffer = outputBuffers[0]
            guard let outRawData = outBuffer.mData else {
                return
            }
            let outChannels = max(1, Int(outBuffer.mNumberChannels))
            let outFrames = Int(outBuffer.mDataByteSize) / (floatSize * outChannels)
            let frameCount = min(inFrames, outFrames)
            guard frameCount > 0 else {
                return
            }
            let outSamples = outRawData.assumingMemoryBound(to: Float.self)

            if outChannels >= 2 {
                if let inRightRaw {
                    let inRight = inRightRaw.assumingMemoryBound(to: Float.self)
                    for frame in 0..<frameCount {
                        let outBase = frame * outChannels
                        outSamples[outBase] = inLeft[frame]
                        outSamples[outBase + 1] = inRight[frame]
                    }
                } else {
                    for frame in 0..<frameCount {
                        let sample = inLeft[frame]
                        let outBase = frame * outChannels
                        outSamples[outBase] = sample
                        outSamples[outBase + 1] = sample
                    }
                }
            } else if let inRightRaw {
                let inRight = inRightRaw.assumingMemoryBound(to: Float.self)
                for frame in 0..<frameCount {
                    outSamples[frame] = (inLeft[frame] + inRight[frame]) * 0.5
                }
            } else {
                memcpy(outSamples, inLeft, frameCount * floatSize)
            }
        }
    }
}
