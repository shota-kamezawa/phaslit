import Foundation
import Testing

@testable import PhaslitDSP

@Suite("StereoSTFTPipeline Tests")
struct StereoSTFTPipelineTests {
    @Test("Rejects invalid STFT configurations")
    func rejectsInvalidConfigurations() {
        let invalidConfigs = [
            DSPConfiguration(fftSize: 1000, hopSize: 250),
            DSPConfiguration(fftSize: 2048, hopSize: 0),
            DSPConfiguration(fftSize: 2048, hopSize: 2048),
            DSPConfiguration(fftSize: 2048, hopSize: 300),
            DSPConfiguration(fftSize: 2, hopSize: 1),
        ]

        for config in invalidConfigs {
            #expect(throws: STFTPipelineError.invalidConfiguration(fftSize: config.fftSize, hopSize: config.hopSize)) {
                _ = try StereoSTFTPipeline(configuration: config)
            }
        }

        let invalidConfigErr = STFTPipelineError.invalidConfiguration(fftSize: 1000, hopSize: 250)
        #expect(invalidConfigErr.errorDescription?.contains("1000") == true)
        #expect(invalidConfigErr.errorDescription?.contains("250") == true)

        let err = STFTPipelineError.fftSetupCreationFailed(fftSize: 2048)
        #expect(err.errorDescription?.contains("2048") == true)

        let invalidRates: [Double] = [0.0, -48_000.0, .nan, .infinity, -.infinity]
        for rate in invalidRates {
            #expect(throws: STFTPipelineError.self) {
                _ = try StereoSTFTPipeline(sampleRate: rate)
            }
        }
        let rateErr = STFTPipelineError.invalidSampleRate(sampleRate: 0.0)
        #expect(rateErr.errorDescription?.contains("0.0") == true)
    }

    @Test("Propagates configured sampleRate into StereoSpectrumBuffers")
    func propagatesSampleRateIntoSpectrumBuffers() throws {
        for expectedRate in [44_100.0, 96_000.0] {
            let pipeline = try StereoSTFTPipeline(sampleRate: expectedRate)
            #expect(pipeline.sampleRate == expectedRate)

            let totalFrames = 4_096
            let input = [Float](repeating: 0.1, count: totalFrames)
            var outLeft = [Float](repeating: 0, count: totalFrames)
            var outRight = [Float](repeating: 0, count: totalFrames)
            var observedRates: [Double] = []

            input.withUnsafeBufferPointer { inPtr in
                outLeft.withUnsafeMutableBufferPointer { outLPtr in
                    outRight.withUnsafeMutableBufferPointer { outRPtr in
                        guard let inBase = inPtr.baseAddress,
                            let outLBase = outLPtr.baseAddress,
                            let outRBase = outRPtr.baseAddress
                        else {
                            return
                        }
                        pipeline.process(
                            inputLeft: inBase,
                            inputRight: inBase,
                            outputLeft: outLBase,
                            outputRight: outRBase,
                            frameCount: totalFrames
                        ) { spectrum in
                            observedRates.append(spectrum.sampleRate)
                        }
                    }
                }
            }

            #expect(!observedRates.isEmpty)
            #expect(observedRates.allSatisfy { $0 == expectedRate })
        }
    }

    @Test("Perfectly reconstructs stereo impulses at exact latencySamples delay")
    func impulsePerfectReconstruction() throws {
        let pipeline = try StereoSTFTPipeline()
        let latency = pipeline.latencySamples
        #expect(latency == 2048)

        let totalFrames = 8192
        var inLeft = [Float](repeating: 0, count: totalFrames)
        var inRight = [Float](repeating: 0, count: totalFrames)
        inLeft[0] = 1.0
        inLeft[1337] = -0.5
        inRight[137] = -0.75
        inRight[2048] = 0.25

        let (outLeft, outRight) = runPipeline(pipeline, left: inLeft, right: inRight, blockSizes: [512])

        let maxLeftError = maxAbsoluteError(
            expected: inLeft,
            actual: outLeft,
            delay: latency,
            comparedFrames: totalFrames - latency
        )
        let maxRightError = maxAbsoluteError(
            expected: inRight,
            actual: outRight,
            delay: latency,
            comparedFrames: totalFrames - latency
        )

        #expect(maxLeftError < 1e-5)
        #expect(maxRightError < 1e-5)

        // Verify the initial latency prefix is strictly silent.
        for index in 0..<latency {
            #expect(abs(outLeft[index]) < 1e-6)
            #expect(abs(outRight[index]) < 1e-6)
        }
    }

    @Test("Perfectly reconstructs stereo sine waves with default 2048/512 Hann STFT")
    func sineWavePerfectReconstruction() throws {
        let pipeline = try StereoSTFTPipeline()
        let latency = pipeline.latencySamples
        let sampleRate = 48_000.0
        let totalFrames = 16_384

        let inLeft = (0..<totalFrames).map { index in
            Float(0.8 * sin(2.0 * Double.pi * 440.0 * Double(index) / sampleRate))
        }
        let inRight = (0..<totalFrames).map { index in
            Float(0.6 * cos(2.0 * Double.pi * 1_000.0 * Double(index) / sampleRate))
        }

        let (outLeft, outRight) = runPipeline(pipeline, left: inLeft, right: inRight, blockSizes: [512])

        let compared = totalFrames - latency
        let maxLeftError = maxAbsoluteError(expected: inLeft, actual: outLeft, delay: latency, comparedFrames: compared)
        let maxRightError = maxAbsoluteError(
            expected: inRight,
            actual: outRight,
            delay: latency,
            comparedFrames: compared
        )
        let leftSNR = signalToNoiseRatioDB(expected: inLeft, actual: outLeft, delay: latency, comparedFrames: compared)
        let rightSNR = signalToNoiseRatioDB(
            expected: inRight,
            actual: outRight,
            delay: latency,
            comparedFrames: compared
        )

        #expect(maxLeftError < 1e-5)
        #expect(maxRightError < 1e-5)
        #expect(leftSNR > 110.0)
        #expect(rightSNR > 110.0)
    }

    @Test("Perfectly reconstructs deterministic stereo white noise")
    func whiteNoisePerfectReconstruction() throws {
        let pipeline = try StereoSTFTPipeline()
        let latency = pipeline.latencySamples
        let totalFrames = 24_576

        var generator = DeterministicPRNG(seed: 0x5EED_CAFE_1234_5678)
        let inLeft = (0..<totalFrames).map { _ in generator.nextUnitFloat() }
        let inRight = (0..<totalFrames).map { _ in generator.nextUnitFloat() }

        let (outLeft, outRight) = runPipeline(pipeline, left: inLeft, right: inRight, blockSizes: [512])

        let compared = totalFrames - latency
        let maxLeftError = maxAbsoluteError(expected: inLeft, actual: outLeft, delay: latency, comparedFrames: compared)
        let maxRightError = maxAbsoluteError(
            expected: inRight,
            actual: outRight,
            delay: latency,
            comparedFrames: compared
        )

        #expect(maxLeftError < 1e-5)
        #expect(maxRightError < 1e-5)
    }

    @Test("Preserves DC and Nyquist components exactly across unpack and repack")
    func dcAndNyquistPerfectReconstruction() throws {
        let pipeline = try StereoSTFTPipeline()
        let latency = pipeline.latencySamples
        let totalFrames = 8192

        // Left: constant DC offset, Right: alternating Nyquist tone + DC offset.
        let inLeft = [Float](repeating: 0.625, count: totalFrames)
        let inRight = (0..<totalFrames).map { index -> Float in
            let nyquist: Float = index.isMultiple(of: 2) ? 0.5 : -0.5
            return -0.25 + nyquist
        }

        let (outLeft, outRight) = runPipeline(pipeline, left: inLeft, right: inRight, blockSizes: [512])

        let compared = totalFrames - latency
        let maxLeftError = maxAbsoluteError(expected: inLeft, actual: outLeft, delay: latency, comparedFrames: compared)
        let maxRightError = maxAbsoluteError(
            expected: inRight,
            actual: outRight,
            delay: latency,
            comparedFrames: compared
        )

        #expect(maxLeftError < 1e-5)
        #expect(maxRightError < 1e-5)
    }

    @Test("Streaming with arbitrary and varying block sizes maintains constant latency and perfect reconstruction")
    func arbitraryAndVaryingBlockSizes() throws {
        let pipeline = try StereoSTFTPipeline()
        let latency = pipeline.latencySamples
        let totalFrames = 16_384

        var generator = DeterministicPRNG(seed: 0x1234_5678_9ABC_DEF0)
        let inLeft = (0..<totalFrames).map { _ in generator.nextUnitFloat() }
        let inRight = (0..<totalFrames).map { _ in generator.nextUnitFloat() }

        // Mix sub-hop, non-divisor (480, 513), single-sample, and multi-hop (3000) block sizes.
        let varyingBlocks = [1, 7, 64, 128, 256, 480, 512, 513, 1024, 3000, 17, 777]
        let (outLeft, outRight) = runPipeline(pipeline, left: inLeft, right: inRight, blockSizes: varyingBlocks)

        let compared = totalFrames - latency
        #expect(maxAbsoluteError(expected: inLeft, actual: outLeft, delay: latency, comparedFrames: compared) < 1e-5)
        #expect(maxAbsoluteError(expected: inRight, actual: outRight, delay: latency, comparedFrames: compared) < 1e-5)
    }

    @Test("Supports in-place processing where input and output pointers alias")
    func inPlaceProcessing() throws {
        let pipeline = try StereoSTFTPipeline()
        let latency = pipeline.latencySamples
        let totalFrames = 8192

        var generator = DeterministicPRNG(seed: 0xABCD_EF01_2345_6789)
        let originalLeft = (0..<totalFrames).map { _ in generator.nextUnitFloat() }
        let originalRight = (0..<totalFrames).map { _ in generator.nextUnitFloat() }

        var leftBuffer = originalLeft
        var rightBuffer = originalRight

        var offset = 0
        let blockSize = 384
        while offset < totalFrames {
            let count = min(blockSize, totalFrames - offset)
            leftBuffer.withUnsafeMutableBufferPointer { lPtr in
                rightBuffer.withUnsafeMutableBufferPointer { rPtr in
                    guard let lBase = lPtr.baseAddress, let rBase = rPtr.baseAddress else {
                        return
                    }
                    pipeline.process(
                        inputLeft: lBase.advanced(by: offset),
                        inputRight: rBase.advanced(by: offset),
                        outputLeft: lBase.advanced(by: offset),
                        outputRight: rBase.advanced(by: offset),
                        frameCount: count
                    )
                }
            }
            offset += count
        }

        let compared = totalFrames - latency
        #expect(
            maxAbsoluteError(expected: originalLeft, actual: leftBuffer, delay: latency, comparedFrames: compared)
                < 1e-5
        )
        #expect(
            maxAbsoluteError(expected: originalRight, actual: rightBuffer, delay: latency, comparedFrames: compared)
                < 1e-5
        )
    }

    @Test("Supports 50% and 87.5% overlap configurations with perfect reconstruction")
    func alternateOverlapConfigurations() throws {
        let configs = [
            DSPConfiguration(fftSize: 1024, hopSize: 512),
            DSPConfiguration(fftSize: 1024, hopSize: 128),
        ]

        var generator = DeterministicPRNG(seed: 0xCAFE_BABE_DEAD_BEEF)
        let totalFrames = 8192
        let inLeft = (0..<totalFrames).map { _ in generator.nextUnitFloat() }
        let inRight = (0..<totalFrames).map { _ in generator.nextUnitFloat() }

        for config in configs {
            let pipeline = try StereoSTFTPipeline(configuration: config)
            let (outLeft, outRight) = runPipeline(pipeline, left: inLeft, right: inRight, blockSizes: [256])
            let compared = totalFrames - pipeline.latencySamples

            #expect(
                maxAbsoluteError(
                    expected: inLeft,
                    actual: outLeft,
                    delay: pipeline.latencySamples,
                    comparedFrames: compared
                ) < 1e-5
            )
            #expect(
                maxAbsoluteError(
                    expected: inRight,
                    actual: outRight,
                    delay: pipeline.latencySamples,
                    comparedFrames: compared
                ) < 1e-5
            )
        }
    }

    @Test("Spectral processor protocol hook modifies stereo channels in the frequency domain")
    func spectralProcessorProtocolHook() throws {
        let gainProcessor = GainSpectralProcessor(leftGain: 0.5, rightGain: 0.0)
        let pipeline = try StereoSTFTPipeline(spectralProcessor: gainProcessor)
        let latency = pipeline.latencySamples
        let sampleRate = 48_000.0
        let totalFrames = 10_240

        let inLeft = (0..<totalFrames).map { index in
            Float(sin(2.0 * Double.pi * 660.0 * Double(index) / sampleRate))
        }
        let inRight = (0..<totalFrames).map { index in
            Float(sin(2.0 * Double.pi * 880.0 * Double(index) / sampleRate))
        }

        let (outLeft, outRight) = runPipeline(pipeline, left: inLeft, right: inRight, blockSizes: [512])

        let expectedLeft = inLeft.map { $0 * 0.5 }
        let expectedRight = [Float](repeating: 0.0, count: totalFrames)
        let compared = totalFrames - latency

        #expect(
            maxAbsoluteError(expected: expectedLeft, actual: outLeft, delay: latency, comparedFrames: compared) < 1e-5
        )
        #expect(
            maxAbsoluteError(expected: expectedRight, actual: outRight, delay: latency, comparedFrames: compared) < 1e-5
        )
    }

    @Test("Closure spectral hook exposes unpacked bins and enables frequency-selective masking")
    func frequencySelectiveMaskingHook() throws {
        let pipeline = try StereoSTFTPipeline()
        let latency = pipeline.latencySamples
        let sampleRate = 48_000.0
        let totalFrames = 16_384

        // Combine 440 Hz and 6000 Hz tones; mask out everything above 2000 Hz.
        let lowTone = (0..<totalFrames).map { index in
            Float(0.5 * sin(2.0 * Double.pi * 440.0 * Double(index) / sampleRate))
        }
        let highTone = (0..<totalFrames).map { index in
            Float(0.5 * sin(2.0 * Double.pi * 6_000.0 * Double(index) / sampleRate))
        }
        let mixed = zip(lowTone, highTone).map(+)

        var outLeft = [Float](repeating: 0, count: totalFrames)
        var outRight = [Float](repeating: 0, count: totalFrames)
        var observedValidBinLayout = true
        var frameHookCalls = 0

        let cutoffBin = Int((2_000.0 / sampleRate) * Double(pipeline.configuration.fftSize))

        mixed.withUnsafeBufferPointer { inPtr in
            outLeft.withUnsafeMutableBufferPointer { outLPtr in
                outRight.withUnsafeMutableBufferPointer { outRPtr in
                    guard let inBase = inPtr.baseAddress,
                        let outLBase = outLPtr.baseAddress,
                        let outRBase = outRPtr.baseAddress
                    else {
                        return
                    }
                    pipeline.process(
                        inputLeft: inBase,
                        inputRight: inBase,
                        outputLeft: outLBase,
                        outputRight: outRBase,
                        frameCount: totalFrames
                    ) { spectrum in
                        frameHookCalls += 1
                        if spectrum.binCount != 1025
                            || spectrum.leftImag[0] != 0
                            || spectrum.leftImag[spectrum.binCount - 1] != 0
                            || spectrum.rightImag[0] != 0
                            || spectrum.rightImag[spectrum.binCount - 1] != 0
                        {
                            observedValidBinLayout = false
                        }
                        for bin in cutoffBin..<spectrum.binCount {
                            spectrum.leftReal[bin] = 0
                            spectrum.leftImag[bin] = 0
                            spectrum.rightReal[bin] = 0
                            spectrum.rightImag[bin] = 0
                        }
                    }
                }
            }
        }

        #expect(frameHookCalls > 0)
        #expect(observedValidBinLayout)

        // Compare steady-state middle region against the pure 440 Hz component.
        let steadyStart = latency + 2048
        let steadyCount = totalFrames - steadyStart - 2048
        let snr = signalToNoiseRatioDB(
            expected: Array(lowTone[(steadyStart - latency)..<(steadyStart - latency + steadyCount)]),
            actual: Array(outLeft[steadyStart..<(steadyStart + steadyCount)]),
            delay: 0,
            comparedFrames: steadyCount
        )
        #expect(snr > 50.0)
    }

    @Test("Reset clears internal state so repeated runs produce identical output")
    func resetProducesIdenticalOutput() throws {
        let pipeline = try StereoSTFTPipeline(spectralProcessor: PassthroughSpectralProcessor())
        var generator = DeterministicPRNG(seed: 0x1122_3344_5566_7788)
        let totalFrames = 6144
        let inLeft = (0..<totalFrames).map { _ in generator.nextUnitFloat() }
        let inRight = (0..<totalFrames).map { _ in generator.nextUnitFloat() }

        let (firstLeft, firstRight) = runPipeline(pipeline, left: inLeft, right: inRight, blockSizes: [512])
        pipeline.reset()
        let (secondLeft, secondRight) = runPipeline(pipeline, left: inLeft, right: inRight, blockSizes: [512])

        #expect(firstLeft == secondLeft)
        #expect(firstRight == secondRight)
    }
}

// MARK: - Helpers

private final class GainSpectralProcessor: StereoSpectralProcessor {
    let leftGain: Float
    let rightGain: Float

    init(leftGain: Float, rightGain: Float) {
        self.leftGain = leftGain
        self.rightGain = rightGain
    }

    func processSpectrum(_ spectrum: StereoSpectrumBuffers) {
        for bin in 0..<spectrum.binCount {
            spectrum.leftReal[bin] *= leftGain
            spectrum.leftImag[bin] *= leftGain
            spectrum.rightReal[bin] *= rightGain
            spectrum.rightImag[bin] *= rightGain
        }
    }
}

private struct DeterministicPRNG {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func nextUnitFloat() -> Float {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        let upper = UInt32(truncatingIfNeeded: state >> 32)
        return (Float(upper) / Float(UInt32.max)) * 2.0 - 1.0
    }
}

private func runPipeline(
    _ pipeline: StereoSTFTPipeline,
    left: [Float],
    right: [Float],
    blockSizes: [Int]
) -> ([Float], [Float]) {
    let totalFrames = min(left.count, right.count)
    var outLeft = [Float](repeating: 0, count: totalFrames)
    var outRight = [Float](repeating: 0, count: totalFrames)

    var offset = 0
    var blockIndex = 0
    while offset < totalFrames {
        let requested = blockSizes[blockIndex % blockSizes.count]
        let chunk = min(requested, totalFrames - offset)
        blockIndex += 1

        left.withUnsafeBufferPointer { inLPtr in
            right.withUnsafeBufferPointer { inRPtr in
                outLeft.withUnsafeMutableBufferPointer { outLPtr in
                    outRight.withUnsafeMutableBufferPointer { outRPtr in
                        guard let inLBase = inLPtr.baseAddress,
                            let inRBase = inRPtr.baseAddress,
                            let outLBase = outLPtr.baseAddress,
                            let outRBase = outRPtr.baseAddress
                        else {
                            return
                        }
                        pipeline.process(
                            inputLeft: inLBase.advanced(by: offset),
                            inputRight: inRBase.advanced(by: offset),
                            outputLeft: outLBase.advanced(by: offset),
                            outputRight: outRBase.advanced(by: offset),
                            frameCount: chunk
                        )
                    }
                }
            }
        }
        offset += chunk
    }

    return (outLeft, outRight)
}

private func maxAbsoluteError(
    expected: [Float],
    actual: [Float],
    delay: Int,
    comparedFrames: Int
) -> Float {
    var maxErr: Float = 0
    for index in 0..<comparedFrames {
        let err = abs(expected[index] - actual[index + delay])
        if err > maxErr {
            maxErr = err
        }
    }
    return maxErr
}

private func signalToNoiseRatioDB(
    expected: [Float],
    actual: [Float],
    delay: Int,
    comparedFrames: Int
) -> Double {
    var signalPower = 0.0
    var noisePower = 0.0
    for index in 0..<comparedFrames {
        let expVal = Double(expected[index])
        let diff = expVal - Double(actual[index + delay])
        signalPower += expVal * expVal
        noisePower += diff * diff
    }
    guard noisePower > 0 else {
        return Double.infinity
    }
    return 10.0 * log10(signalPower / noisePower)
}
