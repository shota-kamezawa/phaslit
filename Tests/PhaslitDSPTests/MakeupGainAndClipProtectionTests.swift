import Foundation
import Testing

@testable import PhaslitDSP

@Suite("Makeup Gain and Clip Protection Tests")
struct MakeupGainAndClipProtectionTests {
    @Test("StereoClipProtector is bit-exact transparent at or below 0 dBFS")
    func clipProtectorTransparentBelowCeiling() {
        var protector = StereoClipProtector(sampleRate: 48_000.0)
        var left: [Float] = [0.0, 0.25, -0.5, 0.99999, 1.0, -1.0, 0.125]
        var right: [Float] = [0.0, -0.75, 0.5, -0.99999, -1.0, 1.0, -0.125]
        let expectedLeft = left
        let expectedRight = right

        left.withUnsafeMutableBufferPointer { lPtr in
            right.withUnsafeMutableBufferPointer { rPtr in
                guard let lBase = lPtr.baseAddress, let rBase = rPtr.baseAddress else { return }
                protector.process(left: lBase, right: rBase, frameCount: lPtr.count)
            }
        }

        #expect(left == expectedLeft)
        #expect(right == expectedRight)
        #expect(protector.envelopeGain == 1.0)
    }

    @Test("StereoClipProtector prevents overs above 0 dBFS and recovers smoothly")
    func clipProtectorLimitsOversAndRecovers() {
        var protector = StereoClipProtector(sampleRate: 48_000.0, ceiling: 1.0, releaseSeconds: 0.05)
        let frameCount = 48_000
        var left = [Float](repeating: 0.2, count: frameCount)
        var right = [Float](repeating: 0.1, count: frameCount)
        left[100] = 4.0
        right[100] = 2.0

        left.withUnsafeMutableBufferPointer { lPtr in
            right.withUnsafeMutableBufferPointer { rPtr in
                guard let lBase = lPtr.baseAddress, let rBase = rPtr.baseAddress else { return }
                protector.process(left: lBase, right: rBase, frameCount: frameCount)
            }
        }

        // Peak at sample 100 is linked so left == 1.0 and right == 0.5 (pan ratio preserved).
        #expect(abs(left[100] - 1.0) < 1e-6)
        #expect(abs(right[100] - 0.5) < 1e-6)
        #expect(left.allSatisfy { abs($0) <= 1.0 })
        #expect(right.allSatisfy { abs($0) <= 1.0 })
        #expect(protector.envelopeGain == 1.0)
    }

    @Test("StereoClipProtector sanitizes non-finite samples and resets cleanly")
    func clipProtectorSanitizesNonFiniteAndResets() {
        var protector = StereoClipProtector(sampleRate: 48_000.0)
        var left: [Float] = [.nan, 2.0, .infinity, -.infinity]
        var right: [Float] = [0.5, -0.5, 0.5, -0.5]

        left.withUnsafeMutableBufferPointer { lPtr in
            right.withUnsafeMutableBufferPointer { rPtr in
                guard let lBase = lPtr.baseAddress, let rBase = rPtr.baseAddress else { return }
                protector.process(left: lBase, right: rBase, frameCount: lPtr.count)
            }
        }

        #expect(left[0] == 0.0)
        #expect(abs(left[1] - 1.0) < 1e-6)
        #expect(abs(right[1] - (-0.25)) < 1e-6)
        #expect(left[2] == 0.0)
        #expect(left[3] == 0.0)
        #expect(protector.envelopeGain < 1.0)

        protector.reset()
        #expect(protector.envelopeGain == 1.0)
    }

    @Test("Wet makeup gain boosts isolated signal by expected dB without affecting 0 dB transparency")
    func makeupGainCompensatesIsolatedLevel() throws {
        let sampleRate = 48_000.0
        let totalFrames = 16_384
        let inputLeft = (0..<totalFrames).map { index in
            Float(0.1 * sin(2.0 * Double.pi * 440.0 * Double(index) / sampleRate))
        }
        let inputRight = inputLeft

        let params0dB = SpatialParameters(pan: 0.0, width: 0.4, mode: .isolate, depth: 1.0, makeupGainDb: 0.0)
        let params6dB = SpatialParameters(pan: 0.0, width: 0.4, mode: .isolate, depth: 1.0, makeupGainDb: 6.0)
        let params12dB = SpatialParameters(pan: 0.0, width: 0.4, mode: .isolate, depth: 1.0, makeupGainDb: 12.0)

        let out0 = try processThroughPipeline(left: inputLeft, right: inputRight, parameters: params0dB)
        let out6 = try processThroughPipeline(left: inputLeft, right: inputRight, parameters: params6dB)
        let out12 = try processThroughPipeline(left: inputLeft, right: inputRight, parameters: params12dB)

        let measureRange = 6_000..<14_000
        let rms0 = rms(of: out0.left, range: measureRange)
        let rms6 = rms(of: out6.left, range: measureRange)
        let rms12 = rms(of: out12.left, range: measureRange)

        let expectedRatio6 = Double(SpatialIsolationProcessor.linearGain(fromDb: 6.0))
        let expectedRatio12 = Double(SpatialIsolationProcessor.linearGain(fromDb: 12.0))

        #expect(rms0 > 0.05)
        #expect(abs((rms6 / rms0) - expectedRatio6) < 0.02)
        #expect(abs((rms12 / rms0) - expectedRatio12) < 0.03)
    }

    @Test("Bypass returns to original 0 dB dry level even with +12 dB makeup gain")
    func bypassPreservesOriginalLevel() throws {
        let sampleRate = 48_000.0
        let totalFrames = 16_384
        let inputLeft = (0..<totalFrames).map { index in
            Float(0.25 * sin(2.0 * Double.pi * 660.0 * Double(index) / sampleRate))
        }
        let inputRight = inputLeft

        let bypassedParams = SpatialParameters(
            pan: 0.0,
            width: 0.35,
            mode: .isolate,
            depth: 1.0,
            bypass: true,
            makeupGainDb: 12.0
        )
        let output = try processThroughPipeline(left: inputLeft, right: inputRight, parameters: bypassedParams)
        let latency = DSPConfiguration.defaultFFTSize
        let compared = totalFrames - latency

        var maxErr: Float = 0.0
        for index in 0..<compared {
            let err = abs(inputLeft[index] - output.left[index + latency])
            if err > maxErr {
                maxErr = err
            }
        }
        #expect(maxErr < 1e-5)
    }

    @Test("High amplitude input with +12 dB makeup gain is clamped within 0 dBFS")
    func highGainPreventsClippingAboveZeroDBFS() throws {
        let sampleRate = 48_000.0
        let totalFrames = 12_288
        let inputLeft = (0..<totalFrames).map { index in
            Float(0.85 * sin(2.0 * Double.pi * 500.0 * Double(index) / sampleRate))
        }
        let inputRight = inputLeft

        let hotParams = SpatialParameters(
            pan: 0.0,
            width: 1.0,
            mode: .isolate,
            depth: 1.0,
            makeupGainDb: 12.0
        )
        let output = try processThroughPipeline(left: inputLeft, right: inputRight, parameters: hotParams)

        #expect(output.left.allSatisfy { $0.isFinite && abs($0) <= 1.0 })
        #expect(output.right.allSatisfy { $0.isFinite && abs($0) <= 1.0 })
    }

    @Test("StereoClipProtector handles invalid config, empty blocks, micro-overs, and huge finite values")
    func clipProtectorEdgeCases() {
        let fallbackProtector = StereoClipProtector(
            sampleRate: 0.0,
            ceiling: -2.0,
            releaseSeconds: .nan
        )
        #expect(fallbackProtector.ceiling == StereoClipProtector.defaultCeiling)
        #expect(fallbackProtector.releaseSeconds == StereoClipProtector.defaultReleaseSeconds)

        var protector = StereoClipProtector(sampleRate: 48_000.0, ceiling: 1.0, releaseSeconds: 0.05)
        var emptyLeft: [Float] = [2.0]
        var emptyRight: [Float] = [2.0]
        emptyLeft.withUnsafeMutableBufferPointer { lPtr in
            emptyRight.withUnsafeMutableBufferPointer { rPtr in
                guard let lBase = lPtr.baseAddress, let rBase = rPtr.baseAddress else { return }
                protector.process(left: lBase, right: rBase, frameCount: 0)
            }
        }
        #expect(emptyLeft[0] == 2.0)
        #expect(protector.envelopeGain == 1.0)

        var microOverLeft = [Float](repeating: 1.0 + 5e-7, count: 64)
        var microOverRight = [Float](repeating: -0.5, count: 64)
        microOverLeft.withUnsafeMutableBufferPointer { lPtr in
            microOverRight.withUnsafeMutableBufferPointer { rPtr in
                guard let lBase = lPtr.baseAddress, let rBase = rPtr.baseAddress else { return }
                protector.process(left: lBase, right: rBase, frameCount: lPtr.count)
            }
        }
        #expect(microOverLeft.allSatisfy { $0.isFinite && abs($0) <= 1.0 })
        #expect(microOverRight.allSatisfy { $0.isFinite && abs($0) <= 1.0 })
        #expect(protector.envelopeGain < 1.0)

        var hugeLeft: [Float] = [.greatestFiniteMagnitude, -1e30, 1e20]
        var hugeRight: [Float] = [-1e30, .greatestFiniteMagnitude, -1e20]
        hugeLeft.withUnsafeMutableBufferPointer { lPtr in
            hugeRight.withUnsafeMutableBufferPointer { rPtr in
                guard let lBase = lPtr.baseAddress, let rBase = rPtr.baseAddress else { return }
                protector.process(left: lBase, right: rBase, frameCount: lPtr.count)
            }
        }
        #expect(hugeLeft.allSatisfy { $0.isFinite && abs($0) <= 1.0 })
        #expect(hugeRight.allSatisfy { $0.isFinite && abs($0) <= 1.0 })
    }

    @Test("linearGain(fromDb:) clamps out-of-range values and sanitizes non-finite inputs")
    func linearGainConversionBounds() {
        #expect(SpatialIsolationProcessor.linearGain(fromDb: 0.0) == 1.0)
        #expect(SpatialIsolationProcessor.linearGain(fromDb: -3.0) == 1.0)
        #expect(SpatialIsolationProcessor.linearGain(fromDb: .nan) == 1.0)
        #expect(SpatialIsolationProcessor.linearGain(fromDb: .infinity) == 1.0)
        #expect(SpatialIsolationProcessor.linearGain(fromDb: -.infinity) == 1.0)

        let expected6 = Float(pow(10.0, 6.0 / 20.0))
        let expected12 = Float(pow(10.0, 12.0 / 20.0))
        #expect(abs(SpatialIsolationProcessor.linearGain(fromDb: 6.0) - expected6) < 1e-6)
        #expect(abs(SpatialIsolationProcessor.linearGain(fromDb: 12.0) - expected12) < 1e-6)
        #expect(abs(SpatialIsolationProcessor.linearGain(fromDb: 24.0) - expected12) < 1e-6)
    }

    @Test("Smoothed makeup gain and bypass converge gradually and snap on reset")
    func smoothedMakeupGainAndReset() throws {
        let sampleRate = 48_000.0
        let blockFrames = 512
        let store = SpatialParameterStore(
            initial: SpatialParameters(pan: 0.0, width: 0.4, mode: .isolate, depth: 1.0, makeupGainDb: 0.0)
        )
        let processor = SpatialIsolationProcessor(
            parameterStore: store,
            smoothingFactor: 0.35,
            fftSize: DSPConfiguration.defaultFFTSize
        )
        let pipeline = try StereoSTFTPipeline(
            configuration: DSPConfiguration(),
            sampleRate: sampleRate,
            spectralProcessor: processor
        )

        var cursor = 0
        func renderBlocks(count: Int) -> [Float] {
            var collected: [Float] = []
            collected.reserveCapacity(count * blockFrames)
            var inLeft = [Float](repeating: 0.0, count: blockFrames)
            var inRight = [Float](repeating: 0.0, count: blockFrames)
            var outLeft = [Float](repeating: 0.0, count: blockFrames)
            var outRight = [Float](repeating: 0.0, count: blockFrames)
            for _ in 0..<count {
                for index in 0..<blockFrames {
                    let s = Float(0.1 * sin(2.0 * Double.pi * 440.0 * Double(cursor + index) / sampleRate))
                    inLeft[index] = s
                    inRight[index] = s
                }
                cursor += blockFrames
                inLeft.withUnsafeBufferPointer { inLPtr in
                    inRight.withUnsafeBufferPointer { inRPtr in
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
                                    inputLeft: inLBase,
                                    inputRight: inRBase,
                                    outputLeft: outLBase,
                                    outputRight: outRBase,
                                    frameCount: blockFrames
                                )
                            }
                        }
                    }
                }
                collected.append(contentsOf: outLeft)
            }
            return collected
        }

        let baseline = renderBlocks(count: 20)
        let baseRMS = rms(of: baseline, range: (baseline.count / 2)..<baseline.count)

        store.update { $0.makeupGainDb = 6.0 }
        let rampUp = renderBlocks(count: 28)
        let earlyRampRMS = rms(of: rampUp, range: 2_048..<3_072)
        let settledRampRMS = rms(of: rampUp, range: (rampUp.count - 4_096)..<rampUp.count)
        let expected6 = Double(SpatialIsolationProcessor.linearGain(fromDb: 6.0))
        #expect(earlyRampRMS > baseRMS * 1.05)
        #expect(earlyRampRMS < baseRMS * expected6 * 0.98)
        #expect(abs((settledRampRMS / baseRMS) - expected6) < 0.05)

        store.update { $0.bypass = true }
        let bypassRamp = renderBlocks(count: 28)
        let settledBypassRMS = rms(of: bypassRamp, range: (bypassRamp.count - 4_096)..<bypassRamp.count)
        #expect(abs((settledBypassRMS / baseRMS) - 1.0) < 0.05)

        store.update {
            $0.bypass = false
            $0.makeupGainDb = 12.0
        }
        pipeline.reset()
        let afterReset = renderBlocks(count: 16)
        let resetRMS = rms(of: afterReset, range: 4_096..<8_192)
        let expected12 = Double(SpatialIsolationProcessor.linearGain(fromDb: 12.0))
        #expect(abs((resetRMS / baseRMS) - expected12) < 0.05)
    }

    @Test("2D spectrum analyzer remains pre-gain invariant across makeup gain changes")
    func spectrumAnalyzerRemainsPreGainInvariant() throws {
        let sampleRate = 48_000.0
        let totalFrames = 8_192
        let inputLeft = (0..<totalFrames).map { index in
            Float(0.3 * sin(2.0 * Double.pi * 1_000.0 * Double(index) / sampleRate))
        }
        let inputRight = inputLeft

        let gridConfig = SpatialSpectrumGridConfiguration()

        func captureSnapshot(makeupGainDb: Float) throws -> SpatialSpectrumSnapshot {
            let buffer = SpatialSpectrumBuffer(configuration: gridConfig)
            buffer.setConsumerActive(true)
            let analyzer = SpatialSpectrumAnalyzer(
                fftSize: DSPConfiguration.defaultFFTSize,
                sampleRate: sampleRate,
                buffer: buffer
            )
            let params = SpatialParameters(
                pan: 0.0,
                width: 0.35,
                mode: .isolate,
                depth: 1.0,
                makeupGainDb: makeupGainDb
            )
            _ = try processThroughPipeline(
                left: inputLeft,
                right: inputRight,
                parameters: params,
                spectrumAnalyzer: analyzer
            )
            var snapshot = SpatialSpectrumSnapshot.silent(configuration: gridConfig)
            let consumed = buffer.readLatest(into: &snapshot)
            #expect(consumed)
            return snapshot
        }

        let snap0 = try captureSnapshot(makeupGainDb: 0.0)
        let snap12 = try captureSnapshot(makeupGainDb: 12.0)

        #expect(snap0.cells == snap12.cells)
    }
}

// MARK: - Helpers

private func processThroughPipeline(
    left: [Float],
    right: [Float],
    parameters: SpatialParameters,
    spectrumAnalyzer: SpatialSpectrumAnalyzer? = nil
) throws -> (left: [Float], right: [Float]) {
    let processor = SpatialIsolationProcessor(
        parameters: parameters,
        smoothingFactor: 1.0,
        spectrumAnalyzer: spectrumAnalyzer,
        fftSize: DSPConfiguration.defaultFFTSize
    )
    let pipeline = try StereoSTFTPipeline(
        configuration: DSPConfiguration(),
        sampleRate: 48_000.0,
        spectralProcessor: processor
    )

    let totalFrames = min(left.count, right.count)
    var outLeft = [Float](repeating: 0.0, count: totalFrames)
    var outRight = [Float](repeating: 0.0, count: totalFrames)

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
                        inputLeft: inLBase,
                        inputRight: inRBase,
                        outputLeft: outLBase,
                        outputRight: outRBase,
                        frameCount: totalFrames
                    )
                }
            }
        }
    }

    return (outLeft, outRight)
}

private func rms(of signal: [Float], range: Range<Int>) -> Double {
    var sum = 0.0
    for index in range {
        let s = Double(signal[index])
        sum += s * s
    }
    return sqrt(sum / Double(range.count))
}
