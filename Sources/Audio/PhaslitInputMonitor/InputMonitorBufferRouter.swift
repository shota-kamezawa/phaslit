import CoreAudio
import Foundation
import PhaslitCoreAudioHAL

/// Pre-computed, POD buffer layout used by `InputMonitorBufferRouter` on the real-time audio thread.
///
/// Contains only value types so it can be read inside a Core Audio IOProc with zero heap
/// allocations, zero locks, and zero Swift ARC traffic.
package struct InputMonitorLayout: Equatable, Sendable {
    /// Starting buffer index in `inInputData` belonging to the monitored hardware input device.
    ///
    /// When running on a Private Aggregate Device where the output sub-device (listed first as clock
    /// master) also exposes input buffers, those buffers precede the monitored input device's buffers.
    package let inputBufferOffset: Int
    /// Number of `AudioBuffer` entries belonging to the monitored hardware input device.
    package let inputBufferCount: Int
    /// Whether the monitored input stream is non-interleaved (planar).
    package let inputIsNonInterleaved: Bool
    /// Total number of logical input channels exposed by the monitored input device.
    package let inputChannelCount: Int
    /// Starting buffer index in `outOutputData` belonging to the target hardware output device.
    package let outputBufferOffset: Int
    /// Number of `AudioBuffer` entries belonging to the target hardware output device.
    package let outputBufferCount: Int
    /// Whether the target output stream is non-interleaved (planar).
    package let outputIsNonInterleaved: Bool
    /// Total number of logical output channels exposed by the target output device.
    package let outputChannelCount: Int

    package init(
        inputBufferOffset: Int,
        inputBufferCount: Int,
        inputIsNonInterleaved: Bool,
        inputChannelCount: Int,
        outputBufferOffset: Int = 0,
        outputBufferCount: Int,
        outputIsNonInterleaved: Bool,
        outputChannelCount: Int
    ) {
        self.inputBufferOffset = inputBufferOffset
        self.inputBufferCount = inputBufferCount
        self.inputIsNonInterleaved = inputIsNonInterleaved
        self.inputChannelCount = inputChannelCount
        self.outputBufferOffset = outputBufferOffset
        self.outputBufferCount = outputBufferCount
        self.outputIsNonInterleaved = outputIsNonInterleaved
        self.outputChannelCount = outputChannelCount
    }

    /// Resolves an `InputMonitorLayout` from input/output stream formats and aggregate buffer lists.
    ///
    /// Supports both single-device monitoring (`leadingInputBufferCount == 0`) and cross-device
    /// Private Aggregate Device monitoring where the output sub-device's input buffers precede the
    /// monitored input device's buffers.
    package static func resolve(
        inputFormat: AudioStreamBasicDescription,
        outputFormat: AudioStreamBasicDescription,
        leadingInputBufferCount: Int = 0,
        inputDeviceBufferChannelCounts: [Int]? = nil,
        aggregateInputBufferChannelCounts: [Int],
        leadingOutputBufferCount: Int = 0,
        outputDeviceBufferChannelCounts: [Int]? = nil,
        aggregateOutputBufferChannelCounts: [Int]? = nil
    ) throws -> InputMonitorLayout {
        try validateFloat32PCM(inputFormat, role: "Monitor input")
        try validateFloat32PCM(outputFormat, role: "Monitor output")

        let inputIsNonInterleaved = (inputFormat.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let inputBufferCount: Int
        let inputChannelCount: Int
        if let customInputCounts = inputDeviceBufferChannelCounts, !customInputCounts.isEmpty {
            let totalChannels = customInputCounts.reduce(0) { $0 + max(0, $1) }
            guard totalChannels > 0 else {
                throw AudioCaptureError.unsupportedAudioFormat(
                    description: "Monitor input stream configuration has 0 channels"
                )
            }
            inputBufferCount = customInputCounts.count
            inputChannelCount = totalChannels
        } else {
            inputChannelCount = Int(inputFormat.mChannelsPerFrame)
            inputBufferCount = inputIsNonInterleaved ? inputChannelCount : 1
        }

        let safeLeadingInput = max(0, leadingInputBufferCount)
        let inputOffset: Int
        if aggregateInputBufferChannelCounts.count >= safeLeadingInput + inputBufferCount {
            inputOffset = safeLeadingInput
        } else if aggregateInputBufferChannelCounts.count >= inputBufferCount {
            inputOffset = aggregateInputBufferChannelCounts.count - inputBufferCount
        } else {
            inputOffset = 0
        }

        let outputIsNonInterleaved = (outputFormat.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let outputBufferCount: Int
        let outputChannelCount: Int
        if let customOutputCounts = outputDeviceBufferChannelCounts, !customOutputCounts.isEmpty {
            let totalChannels = customOutputCounts.reduce(0) { $0 + max(0, $1) }
            guard totalChannels > 0 else {
                throw AudioCaptureError.unsupportedAudioFormat(
                    description: "Monitor output stream configuration has 0 channels"
                )
            }
            outputBufferCount = customOutputCounts.count
            outputChannelCount = totalChannels
        } else {
            outputChannelCount = Int(outputFormat.mChannelsPerFrame)
            outputBufferCount = outputIsNonInterleaved ? outputChannelCount : 1
        }

        let safeLeadingOutput = max(0, leadingOutputBufferCount)
        let outputOffset: Int
        if let aggregateOutputCounts = aggregateOutputBufferChannelCounts, !aggregateOutputCounts.isEmpty {
            if aggregateOutputCounts.count >= safeLeadingOutput + outputBufferCount {
                outputOffset = safeLeadingOutput
            } else if aggregateOutputCounts.count >= outputBufferCount {
                outputOffset = aggregateOutputCounts.count - outputBufferCount
            } else {
                outputOffset = 0
            }
        } else {
            outputOffset = 0
        }

        return InputMonitorLayout(
            inputBufferOffset: inputOffset,
            inputBufferCount: inputBufferCount,
            inputIsNonInterleaved: inputIsNonInterleaved,
            inputChannelCount: inputChannelCount,
            outputBufferOffset: outputOffset,
            outputBufferCount: outputBufferCount,
            outputIsNonInterleaved: outputIsNonInterleaved,
            outputChannelCount: outputChannelCount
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

/// Real-time safe 1-pole exponential gain smoother preventing zipper noise on monitor volume changes.
///
/// Uses double-precision internal accumulation so small per-sample increments never stall against
/// 32-bit float rounding near unity gain, while remaining a POD value type that embeds directly
/// inside an IOProc render context with zero heap allocations or Swift ARC traffic.
package struct InputMonitorGainSmoother: Equatable, Sendable {
    /// Default smoothing time constant (`5 ms`, reaching ~99.3% convergence within ~25 ms).
    package static let defaultTimeConstantSeconds: Double = 0.005
    /// Threshold below which `currentGain` snaps directly to `target` to avoid denormal floats.
    package static let convergenceEpsilon: Float = 1e-6

    private var currentGainStorage: Double
    private let smoothingCoefficientStorage: Double

    /// Current smoothed linear gain.
    package var currentGain: Float {
        Float(currentGainStorage)
    }

    /// Per-sample 1-pole smoothing coefficient `alpha = 1 - exp(-1 / (tau * sampleRate))`.
    package var smoothingCoefficient: Float {
        Float(smoothingCoefficientStorage)
    }

    package init(
        initialGain: Float = InputMonitorParameters.defaultGain,
        sampleRate: Double = 48_000.0,
        timeConstantSeconds: Double = InputMonitorGainSmoother.defaultTimeConstantSeconds
    ) {
        self.currentGainStorage = Double(InputMonitorParameters.sanitizeGain(initialGain))
        self.smoothingCoefficientStorage = Self.doubleCoefficient(
            sampleRate: sampleRate,
            timeConstantSeconds: timeConstantSeconds
        )
    }

    /// Computes the per-sample 1-pole smoothing coefficient `1 - exp(-1 / (timeConstantSeconds * sampleRate))`.
    ///
    /// Returns `1.0` (immediate step) if `sampleRate` or `timeConstantSeconds` is non-positive or non-finite.
    package static func coefficient(sampleRate: Double, timeConstantSeconds: Double) -> Float {
        Float(doubleCoefficient(sampleRate: sampleRate, timeConstantSeconds: timeConstantSeconds))
    }

    /// Advances the smoother by one sample frame toward `target` and returns the smoothed gain.
    @inline(__always)
    package mutating func nextGain(target: Float) -> Float {
        let sanitizedTarget = Double(InputMonitorParameters.sanitizeGain(target))
        let delta = sanitizedTarget - currentGainStorage
        if abs(delta) <= Double(Self.convergenceEpsilon) {
            currentGainStorage = sanitizedTarget
        } else {
            currentGainStorage += smoothingCoefficientStorage * delta
        }
        return Float(currentGainStorage)
    }

    /// Immediately resets the smoother state to `gain` without ramping.
    package mutating func reset(to gain: Float) {
        currentGainStorage = Double(InputMonitorParameters.sanitizeGain(gain))
    }

    private static func doubleCoefficient(sampleRate: Double, timeConstantSeconds: Double) -> Double {
        guard sampleRate.isFinite, sampleRate > 0, timeConstantSeconds.isFinite, timeConstantSeconds > 0 else {
            return 1.0
        }
        let alpha = 1.0 - exp(-1.0 / (timeConstantSeconds * sampleRate))
        guard alpha.isFinite else {
            return 1.0
        }
        return min(max(alpha, 1e-6), 1.0)
    }
}

/// Output of a single real-time `InputMonitorBufferRouter.route(...)` callback pass.
package struct InputMonitorRoutingResult: Equatable, Sendable {
    /// Number of sample frames routed from input to output during the callback.
    package let routedFrames: Int
    /// Pre-gain peak / RMS / clipping measurement for the selected input channel(s).
    package let levelSnapshot: InputMonitorLevelSnapshot

    /// Computed rather than stored (`static let`) so real-time IOProc callers never emit a
    /// `swift_once` lazy-initialization guard.
    package static var empty: InputMonitorRoutingResult {
        InputMonitorRoutingResult(routedFrames: 0, levelSnapshot: .silent)
    }

    package init(routedFrames: Int, levelSnapshot: InputMonitorLevelSnapshot) {
        self.routedFrames = max(0, routedFrames)
        self.levelSnapshot = levelSnapshot
    }
}

/// Real-time safe direct passthrough audio router for hardware input monitoring.
///
/// Performs zero-STFT, unmodified signal routing directly on Core Audio `AudioBufferList`s with:
/// - Interleaved, non-interleaved, and multi-stream multi-channel input/output support
/// - Mono-to-dual-mono (`Ch N -> L & R`), stereo pair (`Ch L/R -> L & R`), and mono-output downmix
/// - Automatic out-of-range channel fallback and zero-filling of all unused output channels/frames
/// - Per-sample 1-pole gain smoothing to eliminate zipper noise
/// - Single-pass pre-gain peak, RMS, and clipping level measurement
///
/// All operations are allocation-free, lock-free, and safe to invoke on a Core Audio IOProc thread.
package enum InputMonitorBufferRouter {
    /// Routes selected input channels directly to output with 1-pole smoothed gain and measures
    /// pre-gain peak / RMS / clipping levels in the same pass.
    @discardableResult
    package static func route(
        input: UnsafePointer<AudioBufferList>?,
        output: UnsafeMutablePointer<AudioBufferList>?,
        layout: InputMonitorLayout,
        parameters: InputMonitorParameters,
        gainSmoother: inout InputMonitorGainSmoother,
        clippingThreshold: Float = InputMonitorLevelSnapshot.defaultClippingThreshold
    ) -> InputMonitorRoutingResult {
        guard let output else {
            return .empty
        }

        let outputBuffers = UnsafeMutableAudioBufferListPointer(output)
        zeroOutputBuffers(outputBuffers)

        guard let input, outputBuffers.count > 0 else {
            return .empty
        }

        let inputBuffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard layout.inputBufferOffset >= 0,
            layout.inputBufferCount > 0,
            layout.inputBufferOffset + layout.inputBufferCount <= inputBuffers.count,
            layout.outputBufferOffset >= 0,
            layout.outputBufferCount > 0,
            layout.outputBufferOffset + layout.outputBufferCount <= outputBuffers.count
        else {
            return .empty
        }

        let actualInputChannels = totalChannelCount(
            in: inputBuffers,
            bufferOffset: layout.inputBufferOffset,
            bufferCount: layout.inputBufferCount
        )
        guard actualInputChannels > 0 else {
            return .empty
        }

        let floatSize = MemoryLayout<Float>.size
        guard
            let outputTarget = resolveOutputTarget(
                in: outputBuffers,
                layout: layout,
                floatSize: floatSize
            )
        else {
            return .empty
        }

        let resolvedRouting = parameters.channelRouting.resolved(forInputChannelCount: actualInputChannels)
        let targetGain = parameters.effectiveGain
        let effectiveClippingThreshold: Float =
            (clippingThreshold.isFinite && clippingThreshold > 0)
            ? clippingThreshold
            : InputMonitorLevelSnapshot.defaultClippingThreshold

        switch resolvedRouting {
        case .mono(let channelIndex):
            guard
                let source = resolveInputChannel(
                    channelIndex: channelIndex,
                    in: inputBuffers,
                    layout: layout,
                    floatSize: floatSize
                )
            else {
                return .empty
            }
            let frameCount = min(source.frameCount, outputTarget.frameCount)
            guard frameCount > 0 else {
                return .empty
            }
            return routeMono(
                source: source,
                outputTarget: outputTarget,
                frameCount: frameCount,
                targetGain: targetGain,
                gainSmoother: &gainSmoother,
                clippingThreshold: effectiveClippingThreshold
            )

        case .stereo(let leftChannelIndex, let rightChannelIndex):
            guard
                let leftSource = resolveInputChannel(
                    channelIndex: leftChannelIndex,
                    in: inputBuffers,
                    layout: layout,
                    floatSize: floatSize
                ),
                let rightSource = resolveInputChannel(
                    channelIndex: rightChannelIndex,
                    in: inputBuffers,
                    layout: layout,
                    floatSize: floatSize
                )
            else {
                return .empty
            }
            let frameCount = min(min(leftSource.frameCount, rightSource.frameCount), outputTarget.frameCount)
            guard frameCount > 0 else {
                return .empty
            }
            return routeStereo(
                leftSource: leftSource,
                rightSource: rightSource,
                outputTarget: outputTarget,
                frameCount: frameCount,
                targetGain: targetGain,
                gainSmoother: &gainSmoother,
                clippingThreshold: effectiveClippingThreshold
            )
        }
    }

    // MARK: - Private Real-Time Helpers

    private struct ChannelSource {
        let samples: UnsafePointer<Float>
        let stride: Int
        let offset: Int
        let frameCount: Int
    }

    private struct ChannelSink {
        let samples: UnsafeMutablePointer<Float>
        let stride: Int
        let offset: Int
        let frameCount: Int
    }

    private struct OutputTarget {
        let left: ChannelSink
        let right: ChannelSink?
        let frameCount: Int
    }

    private static func zeroOutputBuffers(_ outputBuffers: UnsafeMutableAudioBufferListPointer) {
        let bufferCount = outputBuffers.count
        var index = 0
        while index < bufferCount {
            let buffer = outputBuffers[index]
            if let data = buffer.mData, buffer.mDataByteSize > 0 {
                memset(data, 0, Int(buffer.mDataByteSize))
            }
            index &+= 1
        }
    }

    private static func totalChannelCount(
        in buffers: UnsafeMutableAudioBufferListPointer,
        bufferOffset: Int,
        bufferCount: Int
    ) -> Int {
        var total = 0
        var index = 0
        while index < bufferCount {
            total += max(0, Int(buffers[bufferOffset + index].mNumberChannels))
            index &+= 1
        }
        return total
    }

    private static func resolveInputChannel(
        channelIndex: Int,
        in inputBuffers: UnsafeMutableAudioBufferListPointer,
        layout: InputMonitorLayout,
        floatSize: Int
    ) -> ChannelSource? {
        guard channelIndex >= 0 else {
            return nil
        }

        var remaining = channelIndex
        var index = 0
        while index < layout.inputBufferCount {
            let buffer = inputBuffers[layout.inputBufferOffset + index]
            let channelCount = max(0, Int(buffer.mNumberChannels))
            if remaining < channelCount {
                guard let rawData = buffer.mData, channelCount > 0 else {
                    return nil
                }
                let frames = Int(buffer.mDataByteSize) / (floatSize * channelCount)
                guard frames > 0 else {
                    return nil
                }
                return ChannelSource(
                    samples: UnsafePointer(rawData.assumingMemoryBound(to: Float.self)),
                    stride: channelCount,
                    offset: remaining,
                    frameCount: frames
                )
            }
            remaining -= channelCount
            index &+= 1
        }
        return nil
    }

    private static func resolveOutputChannel(
        channelIndex: Int,
        in outputBuffers: UnsafeMutableAudioBufferListPointer,
        layout: InputMonitorLayout,
        floatSize: Int
    ) -> ChannelSink? {
        guard channelIndex >= 0 else {
            return nil
        }

        var remaining = channelIndex
        var index = 0
        while index < layout.outputBufferCount {
            let buffer = outputBuffers[layout.outputBufferOffset + index]
            let channelCount = max(0, Int(buffer.mNumberChannels))
            if remaining < channelCount {
                guard let rawData = buffer.mData, channelCount > 0 else {
                    return nil
                }
                let frames = Int(buffer.mDataByteSize) / (floatSize * channelCount)
                guard frames > 0 else {
                    return nil
                }
                return ChannelSink(
                    samples: rawData.assumingMemoryBound(to: Float.self),
                    stride: channelCount,
                    offset: remaining,
                    frameCount: frames
                )
            }
            remaining -= channelCount
            index &+= 1
        }
        return nil
    }

    private static func resolveOutputTarget(
        in outputBuffers: UnsafeMutableAudioBufferListPointer,
        layout: InputMonitorLayout,
        floatSize: Int
    ) -> OutputTarget? {
        guard
            let left = resolveOutputChannel(
                channelIndex: 0,
                in: outputBuffers,
                layout: layout,
                floatSize: floatSize
            )
        else {
            return nil
        }

        let right = resolveOutputChannel(
            channelIndex: 1,
            in: outputBuffers,
            layout: layout,
            floatSize: floatSize
        )
        let frameCount = right.map { min(left.frameCount, $0.frameCount) } ?? left.frameCount
        guard frameCount > 0 else {
            return nil
        }
        return OutputTarget(left: left, right: right, frameCount: frameCount)
    }

    private static func routeMono(
        source: ChannelSource,
        outputTarget: OutputTarget,
        frameCount: Int,
        targetGain: Float,
        gainSmoother: inout InputMonitorGainSmoother,
        clippingThreshold: Float
    ) -> InputMonitorRoutingResult {
        var peak: Float = 0
        var sumSquares: Double = 0
        var clipped = false

        let inPtr = source.samples
        let inStride = source.stride
        let inOffset = source.offset
        let outLeftPtr = outputTarget.left.samples
        let outLeftStride = outputTarget.left.stride
        let outLeftOffset = outputTarget.left.offset

        if let outRight = outputTarget.right {
            let outRightPtr = outRight.samples
            let outRightStride = outRight.stride
            let outRightOffset = outRight.offset

            var frame = 0
            while frame < frameCount {
                let rawSample = inPtr[frame * inStride + inOffset]
                let sample: Float = rawSample.isFinite ? rawSample : 0
                let magnitude = abs(sample)
                if magnitude > peak {
                    peak = magnitude
                }
                if magnitude >= clippingThreshold {
                    clipped = true
                }
                sumSquares += Double(sample) * Double(sample)

                let gain = gainSmoother.nextGain(target: targetGain)
                let outputSample = sample * gain
                outLeftPtr[frame * outLeftStride + outLeftOffset] = outputSample
                outRightPtr[frame * outRightStride + outRightOffset] = outputSample
                frame &+= 1
            }
        } else {
            var frame = 0
            while frame < frameCount {
                let rawSample = inPtr[frame * inStride + inOffset]
                let sample: Float = rawSample.isFinite ? rawSample : 0
                let magnitude = abs(sample)
                if magnitude > peak {
                    peak = magnitude
                }
                if magnitude >= clippingThreshold {
                    clipped = true
                }
                sumSquares += Double(sample) * Double(sample)

                let gain = gainSmoother.nextGain(target: targetGain)
                outLeftPtr[frame * outLeftStride + outLeftOffset] = sample * gain
                frame &+= 1
            }
        }

        let rms = Float(sqrt(sumSquares / Double(frameCount)))
        let snapshot = InputMonitorLevelSnapshot(
            leftPeak: peak,
            rightPeak: peak,
            leftRMS: rms,
            rightRMS: rms,
            isClipping: clipped,
            frameCount: frameCount
        )
        return InputMonitorRoutingResult(routedFrames: frameCount, levelSnapshot: snapshot)
    }

    private static func routeStereo(
        leftSource: ChannelSource,
        rightSource: ChannelSource,
        outputTarget: OutputTarget,
        frameCount: Int,
        targetGain: Float,
        gainSmoother: inout InputMonitorGainSmoother,
        clippingThreshold: Float
    ) -> InputMonitorRoutingResult {
        var leftPeak: Float = 0
        var rightPeak: Float = 0
        var leftSumSquares: Double = 0
        var rightSumSquares: Double = 0
        var clipped = false

        let inLeftPtr = leftSource.samples
        let inLeftStride = leftSource.stride
        let inLeftOffset = leftSource.offset
        let inRightPtr = rightSource.samples
        let inRightStride = rightSource.stride
        let inRightOffset = rightSource.offset

        let outLeftPtr = outputTarget.left.samples
        let outLeftStride = outputTarget.left.stride
        let outLeftOffset = outputTarget.left.offset

        if let outRight = outputTarget.right {
            let outRightPtr = outRight.samples
            let outRightStride = outRight.stride
            let outRightOffset = outRight.offset

            var frame = 0
            while frame < frameCount {
                let rawLeft = inLeftPtr[frame * inLeftStride + inLeftOffset]
                let rawRight = inRightPtr[frame * inRightStride + inRightOffset]
                let sampleLeft: Float = rawLeft.isFinite ? rawLeft : 0
                let sampleRight: Float = rawRight.isFinite ? rawRight : 0

                let magLeft = abs(sampleLeft)
                let magRight = abs(sampleRight)
                if magLeft > leftPeak {
                    leftPeak = magLeft
                }
                if magRight > rightPeak {
                    rightPeak = magRight
                }
                if magLeft >= clippingThreshold || magRight >= clippingThreshold {
                    clipped = true
                }
                leftSumSquares += Double(sampleLeft) * Double(sampleLeft)
                rightSumSquares += Double(sampleRight) * Double(sampleRight)

                let gain = gainSmoother.nextGain(target: targetGain)
                outLeftPtr[frame * outLeftStride + outLeftOffset] = sampleLeft * gain
                outRightPtr[frame * outRightStride + outRightOffset] = sampleRight * gain
                frame &+= 1
            }
        } else {
            var frame = 0
            while frame < frameCount {
                let rawLeft = inLeftPtr[frame * inLeftStride + inLeftOffset]
                let rawRight = inRightPtr[frame * inRightStride + inRightOffset]
                let sampleLeft: Float = rawLeft.isFinite ? rawLeft : 0
                let sampleRight: Float = rawRight.isFinite ? rawRight : 0

                let magLeft = abs(sampleLeft)
                let magRight = abs(sampleRight)
                if magLeft > leftPeak {
                    leftPeak = magLeft
                }
                if magRight > rightPeak {
                    rightPeak = magRight
                }
                if magLeft >= clippingThreshold || magRight >= clippingThreshold {
                    clipped = true
                }
                leftSumSquares += Double(sampleLeft) * Double(sampleLeft)
                rightSumSquares += Double(sampleRight) * Double(sampleRight)

                let gain = gainSmoother.nextGain(target: targetGain)
                outLeftPtr[frame * outLeftStride + outLeftOffset] = (sampleLeft + sampleRight) * 0.5 * gain
                frame &+= 1
            }
        }

        let leftRMS = Float(sqrt(leftSumSquares / Double(frameCount)))
        let rightRMS = Float(sqrt(rightSumSquares / Double(frameCount)))
        let snapshot = InputMonitorLevelSnapshot(
            leftPeak: leftPeak,
            rightPeak: rightPeak,
            leftRMS: leftRMS,
            rightRMS: rightRMS,
            isClipping: clipped,
            frameCount: frameCount
        )
        return InputMonitorRoutingResult(routedFrames: frameCount, levelSnapshot: snapshot)
    }
}
