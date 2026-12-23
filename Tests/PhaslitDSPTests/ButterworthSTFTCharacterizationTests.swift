import Accelerate
import Foundation
import Testing

@testable import PhaslitDSP

@Suite("4th-Order Butterworth STFT Mask Characterization Tests")
struct ButterworthSTFTCharacterizationTests {
    private static let sampleRate: Double = 48_000.0
    private static let inputAmplitude: Float = 0.5
    private static let referenceFFTSize: Int = 65_536
    private static let probeFrequenciesHz: [Double] = [10.0, 20.0, 25.0, 35.0, 80.0, 200.0]
    private static let sineTotalFrames: Int = 16_384
    private static let steadyRange: Range<Int> = 4_096..<12_288

    private struct ImpulseMetrics {
        let preRingingEnergyRatioDB: Double
        let edgeTailEnergyRatioDB: Double
        let circularWrapAliasRatioDB: Double
    }

    private struct SineToneMetrics {
        let gainDB: Double
        let thdPlusNRelInputDB: Double
        let maxSpuriousRelInputDB: Double
    }

    @Test("Impulse response pre-ringing and circular wrap-around remain bounded across presets, modes, and cutoffs")
    func impulseResponsePreRingingAndCircularWrapAroundBounds() throws {
        struct Expectation {
            let preset: DSPFFTPreset
            let mode: SpatialIsolationMode
            let cutoffHz: Float
            let preMaxDB: Double
            let wrapMaxDB: Double
            let edgeMaxDB: Double
        }

        let isolateExpectations: [Expectation] = [
            Expectation(
                preset: .standard, mode: .isolate, cutoffHz: 80.0, preMaxDB: -27.0, wrapMaxDB: -76.0, edgeMaxDB: -79.0),
            Expectation(
                preset: .standard, mode: .isolate, cutoffHz: 20.0, preMaxDB: -36.0, wrapMaxDB: -47.0, edgeMaxDB: -58.0),
            Expectation(
                preset: .lowLatency, mode: .isolate, cutoffHz: 80.0, preMaxDB: -27.0, wrapMaxDB: -57.0, edgeMaxDB: -59.0
            ),
            Expectation(
                preset: .lowLatency, mode: .isolate, cutoffHz: 20.0, preMaxDB: -34.0, wrapMaxDB: -42.0, edgeMaxDB: -53.0
            ),
        ]

        let cutExpectations: [Expectation] = [
            Expectation(
                preset: .standard, mode: .cut, cutoffHz: 80.0, preMaxDB: -2.76, wrapMaxDB: -50.0, edgeMaxDB: -53.0),
            Expectation(
                preset: .standard, mode: .cut, cutoffHz: 20.0, preMaxDB: -2.76, wrapMaxDB: -12.0, edgeMaxDB: -23.0),
            Expectation(
                preset: .lowLatency, mode: .cut, cutoffHz: 80.0, preMaxDB: -2.76, wrapMaxDB: -31.0, edgeMaxDB: -32.0),
            Expectation(
                preset: .lowLatency, mode: .cut, cutoffHz: 20.0, preMaxDB: -2.76, wrapMaxDB: -9.0, edgeMaxDB: -20.0),
        ]

        let refLog2n = vDSP_Length(Self.referenceFFTSize.trailingZeroBitCount)
        guard let refSetup = vDSP_create_fftsetupD(refLog2n, FFTRadix(kFFTRadix2)) else {
            preconditionFailure("Failed to allocate reference Double FFT setup")
        }
        defer { vDSP_destroy_fftsetupD(refSetup) }

        let maxIdealOffset = DSPFFTPreset.standard.fftSize - 1
        var idealCache: [String: [Double]] = [:]
        func cachedIdealIR(mode: SpatialIsolationMode, cutoffHz: Float) -> [Double] {
            let key = "\(mode.rawValue)-\(Int(cutoffHz))"
            if let existing = idealCache[key] {
                return existing
            }
            let computed = computeIdealImpulseResponse(
                setup: refSetup,
                log2n: refLog2n,
                mode: mode,
                cutoffHz: cutoffHz,
                maxOffset: maxIdealOffset
            )
            idealCache[key] = computed
            return computed
        }

        for exp in isolateExpectations {
            let idealIR = cachedIdealIR(mode: exp.mode, cutoffHz: exp.cutoffHz)
            let metrics = try measureImpulseMetrics(
                preset: exp.preset,
                mode: exp.mode,
                cutoffHz: exp.cutoffHz,
                idealIR: idealIR,
                idealCenterIndex: maxIdealOffset
            )
            #expect(metrics.preRingingEnergyRatioDB < exp.preMaxDB)
            #expect(metrics.circularWrapAliasRatioDB < exp.wrapMaxDB)
            #expect(metrics.edgeTailEnergyRatioDB < exp.edgeMaxDB)
        }

        for exp in cutExpectations {
            let idealIR = cachedIdealIR(mode: exp.mode, cutoffHz: exp.cutoffHz)
            let metrics = try measureImpulseMetrics(
                preset: exp.preset,
                mode: exp.mode,
                cutoffHz: exp.cutoffHz,
                idealIR: idealIR,
                idealCenterIndex: maxIdealOffset
            )
            #expect(abs(metrics.preRingingEnergyRatioDB - (-3.01)) < 0.25)
            #expect(metrics.circularWrapAliasRatioDB < exp.wrapMaxDB)
            #expect(metrics.edgeTailEnergyRatioDB < exp.edgeMaxDB)
        }
    }

    @Test("Low-frequency aliasing distortion stays bounded and band response meets sanity checks")
    func lowFrequencyAliasingDistortionAndBandResponseBounds() throws {
        let steadyCount = Self.steadyRange.count
        let resLog2n = vDSP_Length(steadyCount.trailingZeroBitCount)
        guard let resSetup = vDSP_create_fftsetupD(resLog2n, FFTRadix(kFFTRadix2)) else {
            preconditionFailure("Failed to allocate residual Double FFT setup")
        }
        defer { vDSP_destroy_fftsetupD(resSetup) }

        var residualWindow = [Double](repeating: 0.0, count: steadyCount)
        var windowSum = 0.0
        for index in 0..<steadyCount {
            let weight = 0.5 * (1.0 - cos(2.0 * Double.pi * Double(index) / Double(steadyCount)))
            residualWindow[index] = weight
            windowSum += weight
        }

        let thresholds: [(DSPFFTPreset, Float, Double)] = [
            (.standard, 80.0, -60.0),
            (.standard, 20.0, -45.0),
            (.lowLatency, 80.0, -52.0),
            (.lowLatency, 20.0, -44.0),
        ]

        for (preset, cutoffHz, maxAllowedDB) in thresholds {
            for mode in [SpatialIsolationMode.isolate, SpatialIsolationMode.cut] {
                let pipeline = try makePipeline(preset: preset, mode: mode, cutoffHz: cutoffHz)
                var worstTHDN = -Double.infinity
                var worstSpurious = -Double.infinity
                var gainsByFreq: [Double: Double] = [:]

                for freqHz in Self.probeFrequenciesHz {
                    let tone = measureSineTone(
                        pipeline: pipeline,
                        frequencyHz: freqHz,
                        residualSetup: resSetup,
                        residualLog2n: resLog2n,
                        residualWindow: residualWindow,
                        residualWindowSum: windowSum
                    )
                    worstTHDN = max(worstTHDN, tone.thdPlusNRelInputDB)
                    worstSpurious = max(worstSpurious, tone.maxSpuriousRelInputDB)
                    gainsByFreq[freqHz] = tone.gainDB
                }

                #expect(worstTHDN < maxAllowedDB)
                #expect(worstSpurious < maxAllowedDB)

                if mode == .isolate && cutoffHz == 80.0 {
                    let stopbandLimit = preset == .standard ? -30.0 : -20.0
                    #expect((gainsByFreq[20.0] ?? 0.0) < stopbandLimit)
                    #expect(abs((gainsByFreq[80.0] ?? 0.0) - (-3.01)) < 1.5)
                    #expect((gainsByFreq[200.0] ?? -100.0) > -0.2)
                } else if mode == .isolate && cutoffHz == 20.0 {
                    if preset == .standard {
                        #expect((gainsByFreq[10.0] ?? 0.0) < -6.0)
                        #expect(abs((gainsByFreq[20.0] ?? 0.0) - (-3.01)) < 1.5)
                    } else {
                        #expect((gainsByFreq[10.0] ?? 0.0) < -7.0)
                    }
                    #expect((gainsByFreq[80.0] ?? -100.0) > -0.2)
                } else if mode == .cut && cutoffHz == 80.0 {
                    #expect((gainsByFreq[20.0] ?? -100.0) > -1.0)
                    #expect((gainsByFreq[200.0] ?? 0.0) < -60.0)
                }
            }
        }
    }

    @Test("Isolate and Cut reconstruct delayed center-panned multi-tone input")
    func isolateAndCutComplementaryReconstruction() throws {
        let totalFrames = 16_384
        let input = (0..<totalFrames).map { index in
            let t = Double(index) / Self.sampleRate
            let sum =
                0.15 * sin(2.0 * Double.pi * 20.0 * t)
                + 0.15 * sin(2.0 * Double.pi * 40.0 * t)
                + 0.15 * sin(2.0 * Double.pi * 120.0 * t)
            return Float(sum)
        }

        for preset in [DSPFFTPreset.standard, DSPFFTPreset.lowLatency] {
            for cutoffHz: Float in [20.0, 80.0] {
                let isoPipeline = try makePipeline(preset: preset, mode: .isolate, cutoffHz: cutoffHz)
                let cutPipeline = try makePipeline(preset: preset, mode: .cut, cutoffHz: cutoffHz)
                let (isoL, isoR) = runPipeline(isoPipeline, left: input, right: input, blockSize: preset.hopSize)
                let (cutL, cutR) = runPipeline(cutPipeline, left: input, right: input, blockSize: preset.hopSize)

                let delay = isoPipeline.latencySamples
                var maxError = 0.0
                for index in delay..<totalFrames {
                    let expected = Double(input[index - delay])
                    maxError = max(maxError, abs(Double(isoL[index] + cutL[index]) - expected))
                    maxError = max(maxError, abs(Double(isoR[index] + cutR[index]) - expected))
                }
                #expect(maxError < 1e-4)
            }
        }
    }

    // MARK: - Helpers

    private func makePipeline(
        preset: DSPFFTPreset,
        mode: SpatialIsolationMode,
        cutoffHz: Float
    ) throws -> StereoSTFTPipeline {
        let processor = SpatialIsolationProcessor(
            parameters: SpatialParameters(
                pan: 0.0,
                width: 0.35,
                mode: mode,
                depth: 1.0,
                hpfEnabled: true,
                hpfFrequencyHz: cutoffHz
            ),
            smoothingFactor: 1.0,
            fftSize: preset.fftSize
        )
        return try StereoSTFTPipeline(
            configuration: preset.configuration,
            sampleRate: Self.sampleRate,
            spectralProcessor: processor
        )
    }

    private func measureImpulseMetrics(
        preset: DSPFFTPreset,
        mode: SpatialIsolationMode,
        cutoffHz: Float,
        idealIR: [Double],
        idealCenterIndex: Int
    ) throws -> ImpulseMetrics {
        let fftSize = preset.fftSize
        let hopSize = preset.hopSize
        let totalFrames = fftSize * 5
        let halfFFT = fftSize / 2
        let hannWindow = (0..<fftSize).map { index in
            0.5 * (1.0 - cos(2.0 * Double.pi * Double(index) / Double(fftSize)))
        }
        let phases = [0, hopSize / 4, hopSize / 2, (3 * hopSize) / 4]

        var worstPreEnergy = -Double.infinity
        var worstEdgeEnergy = -Double.infinity
        var worstWrapAlias = -Double.infinity

        for phase in phases {
            let impulseIndex = fftSize * 2 + phase
            var input = [Float](repeating: 0.0, count: totalFrames)
            input[impulseIndex] = Self.inputAmplitude

            let pipeline = try makePipeline(preset: preset, mode: mode, cutoffHz: cutoffHz)
            let (outL, outR) = runPipeline(pipeline, left: input, right: input, blockSize: hopSize)
            let center = impulseIndex + pipeline.latencySamples

            for index in 0..<totalFrames {
                #expect(abs(outL[index] - outR[index]) < 1e-6)
                if abs(index - center) >= fftSize {
                    #expect(abs(outL[index]) < 1e-6)
                }
            }

            let windowAuto = computeWindowAutocorrelation(
                window: hannWindow,
                fftSize: fftSize,
                hopSize: hopSize,
                phase: phase
            )

            var totalEnergy = 0.0
            var preEnergy = 0.0
            var edgeEnergy = 0.0
            var wrapAliasEnergy = 0.0

            let scale = 1.0 / Double(Self.inputAmplitude)
            for offset in -(fftSize - 1)...(fftSize - 1) {
                let actual = Double(outL[center + offset]) * scale
                let ideal = idealIR[idealCenterIndex + offset]
                let linWin = ideal * windowAuto[offset + (fftSize - 1)]

                totalEnergy += actual * actual
                if offset < 0 {
                    preEnergy += actual * actual
                }
                if abs(offset) >= halfFFT {
                    edgeEnergy += actual * actual
                }
                let wrapDiff = actual - linWin
                wrapAliasEnergy += wrapDiff * wrapDiff
            }

            worstPreEnergy = max(worstPreEnergy, powerRatioDB(preEnergy, reference: totalEnergy))
            worstEdgeEnergy = max(worstEdgeEnergy, powerRatioDB(edgeEnergy, reference: totalEnergy))
            worstWrapAlias = max(worstWrapAlias, powerRatioDB(wrapAliasEnergy, reference: totalEnergy))
        }

        return ImpulseMetrics(
            preRingingEnergyRatioDB: worstPreEnergy,
            edgeTailEnergyRatioDB: worstEdgeEnergy,
            circularWrapAliasRatioDB: worstWrapAlias
        )
    }

    private func computeWindowAutocorrelation(
        window: [Double],
        fftSize: Int,
        hopSize: Int,
        phase: Int
    ) -> [Double] {
        let overlapCount = fftSize / hopSize
        var result = [Double](repeating: 0.0, count: 2 * fftSize - 1)
        for offset in -(fftSize - 1)...(fftSize - 1) {
            var sum = 0.0
            for frame in 0..<overlapCount {
                let n = phase + frame * hopSize
                let nShifted = n + offset
                if nShifted >= 0 && nShifted < fftSize {
                    sum += window[n] * window[nShifted]
                }
            }
            result[offset + (fftSize - 1)] = sum / 1.5
        }
        return result
    }

    private func computeIdealImpulseResponse(
        setup: FFTSetupD,
        log2n: vDSP_Length,
        mode: SpatialIsolationMode,
        cutoffHz: Float,
        maxOffset: Int
    ) -> [Double] {
        let refN = Self.referenceFFTSize
        let halfN = refN / 2
        let binStep = Self.sampleRate / Double(refN)

        var real = [Double](repeating: 0.0, count: halfN)
        var imag = [Double](repeating: 0.0, count: halfN)
        real[0] = maskGain(at: 0.0, cutoffHz: cutoffHz, mode: mode)
        imag[0] = maskGain(at: Float(Double(halfN) * binStep), cutoffHz: cutoffHz, mode: mode)
        for bin in 1..<halfN {
            real[bin] = maskGain(at: Float(Double(bin) * binStep), cutoffHz: cutoffHz, mode: mode)
        }

        var interleaved = [Double](repeating: 0.0, count: refN)
        real.withUnsafeMutableBufferPointer { realPtr in
            imag.withUnsafeMutableBufferPointer { imagPtr in
                guard let realBase = realPtr.baseAddress, let imagBase = imagPtr.baseAddress else { return }
                var split = DSPDoubleSplitComplex(realp: realBase, imagp: imagBase)
                vDSP_fft_zripD(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Inverse))
                interleaved.withUnsafeMutableBufferPointer { outPtr in
                    guard let outBase = outPtr.baseAddress else { return }
                    outBase.withMemoryRebound(to: DSPDoubleComplex.self, capacity: halfN) { complexPtr in
                        vDSP_ztocD(&split, 1, complexPtr, 2, vDSP_Length(halfN))
                    }
                }
            }
        }

        let invN = 1.0 / Double(refN)
        var response = [Double](repeating: 0.0, count: 2 * maxOffset + 1)
        for offset in -maxOffset...maxOffset {
            let wrapped = (offset % refN + refN) % refN
            response[offset + maxOffset] = interleaved[wrapped] * invN
        }
        return response
    }

    private func maskGain(at frequencyHz: Float, cutoffHz: Float, mode: SpatialIsolationMode) -> Double {
        let hp = Double(SpatialIsolationProcessor.highPassGain(at: frequencyHz, cutoffHz: cutoffHz))
        return mode == .isolate ? hp : (1.0 - hp)
    }

    private func measureSineTone(
        pipeline: StereoSTFTPipeline,
        frequencyHz: Double,
        residualSetup: FFTSetupD,
        residualLog2n: vDSP_Length,
        residualWindow: [Double],
        residualWindowSum: Double
    ) -> SineToneMetrics {
        pipeline.reset()
        let omega = 2.0 * Double.pi * frequencyHz / Self.sampleRate
        let inputAmp = Double(Self.inputAmplitude)
        let input = (0..<Self.sineTotalFrames).map { index in
            Float(inputAmp * sin(omega * Double(index)))
        }
        let (outL, _) = runPipeline(pipeline, left: input, right: input, blockSize: pipeline.configuration.hopSize)

        var cc = 0.0
        var ss = 0.0
        var cs = 0.0
        var cy = 0.0
        var sy = 0.0
        var inputEnergy = 0.0
        for index in Self.steadyRange {
            let c = cos(omega * Double(index))
            let s = sin(omega * Double(index))
            let y = Double(outL[index])
            let x = Double(input[index])
            cc += c * c
            ss += s * s
            cs += c * s
            cy += c * y
            sy += s * y
            inputEnergy += x * x
        }
        let det = cc * ss - cs * cs
        let coeffA = (ss * cy - cs * sy) / det
        let coeffB = (-cs * cy + cc * sy) / det
        let fundAmp = hypot(coeffA, coeffB)

        let steadyCount = Self.steadyRange.count
        var windowedResidual = [Double](repeating: 0.0, count: steadyCount)
        var residualEnergy = 0.0
        for (localIdx, index) in Self.steadyRange.enumerated() {
            let c = cos(omega * Double(index))
            let s = sin(omega * Double(index))
            let r = Double(outL[index]) - (coeffA * c + coeffB * s)
            windowedResidual[localIdx] = r * residualWindow[localIdx]
            residualEnergy += r * r
        }

        let spurAmp = maxResidualSpuriousPeak(
            windowedResidual: &windowedResidual,
            setup: residualSetup,
            log2n: residualLog2n,
            windowSum: residualWindowSum
        )
        return SineToneMetrics(
            gainDB: amplitudeRatioDB(fundAmp, reference: inputAmp),
            thdPlusNRelInputDB: powerRatioDB(residualEnergy, reference: inputEnergy),
            maxSpuriousRelInputDB: amplitudeRatioDB(spurAmp, reference: inputAmp)
        )
    }

    private func maxResidualSpuriousPeak(
        windowedResidual: inout [Double],
        setup: FFTSetupD,
        log2n: vDSP_Length,
        windowSum: Double
    ) -> Double {
        let halfCount = windowedResidual.count / 2
        var real = [Double](repeating: 0.0, count: halfCount)
        var imag = [Double](repeating: 0.0, count: halfCount)
        real.withUnsafeMutableBufferPointer { realPtr in
            imag.withUnsafeMutableBufferPointer { imagPtr in
                guard let realBase = realPtr.baseAddress, let imagBase = imagPtr.baseAddress else { return }
                var split = DSPDoubleSplitComplex(realp: realBase, imagp: imagBase)
                windowedResidual.withUnsafeMutableBufferPointer { winPtr in
                    guard let winBase = winPtr.baseAddress else { return }
                    winBase.withMemoryRebound(to: DSPDoubleComplex.self, capacity: halfCount) { complexPtr in
                        vDSP_ctozD(complexPtr, 2, &split, 1, vDSP_Length(halfCount))
                    }
                }
                vDSP_fft_zripD(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
            }
        }

        let dcAmp = abs(real[0]) / (2.0 * windowSum)
        let nyquistAmp = abs(imag[0]) / (2.0 * windowSum)
        var maxAmp = max(dcAmp, nyquistAmp)
        for bin in 1..<halfCount {
            let amp = hypot(real[bin], imag[bin]) / windowSum
            if amp > maxAmp {
                maxAmp = amp
            }
        }
        return maxAmp
    }

    private func runPipeline(
        _ pipeline: StereoSTFTPipeline,
        left: [Float],
        right: [Float],
        blockSize: Int
    ) -> (left: [Float], right: [Float]) {
        let totalFrames = left.count
        var outLeft = [Float](repeating: 0.0, count: totalFrames)
        var outRight = [Float](repeating: 0.0, count: totalFrames)
        var offset = 0

        left.withUnsafeBufferPointer { inLPtr in
            right.withUnsafeBufferPointer { inRPtr in
                outLeft.withUnsafeMutableBufferPointer { outLPtr in
                    outRight.withUnsafeMutableBufferPointer { outRPtr in
                        guard let inL = inLPtr.baseAddress,
                            let inR = inRPtr.baseAddress,
                            let outL = outLPtr.baseAddress,
                            let outR = outRPtr.baseAddress
                        else {
                            return
                        }
                        while offset < totalFrames {
                            let chunk = min(blockSize, totalFrames - offset)
                            pipeline.process(
                                inputLeft: inL.advanced(by: offset),
                                inputRight: inR.advanced(by: offset),
                                outputLeft: outL.advanced(by: offset),
                                outputRight: outR.advanced(by: offset),
                                frameCount: chunk
                            )
                            offset += chunk
                        }
                    }
                }
            }
        }
        return (outLeft, outRight)
    }

    private func powerRatioDB(_ power: Double, reference: Double) -> Double {
        10.0 * log10(max(power, 1e-30) / max(reference, 1e-30))
    }

    private func amplitudeRatioDB(_ amplitude: Double, reference: Double) -> Double {
        20.0 * log10(max(amplitude, 1e-30) / max(reference, 1e-30))
    }
}
