import Foundation
import Testing

@testable import PhaslitDSP

@Suite("Motion Axis DSP Tests")
struct MotionAxisTests {
    // MARK: - SpatialParameters & Seqlock Compatibility

    @Test("SpatialParameters encodes, decodes, and falls back to space axis for legacy JSON")
    func spatialParametersAxisCodableAndLegacyFallback() throws {
        let motionParams = SpatialParameters(
            pan: 0.68,
            width: 0.70,
            mode: .isolate,
            axis: .motion,
            depth: 0.95,
            monoMonitor: false,
            bypass: true,
            hpfEnabled: true,
            hpfFrequencyHz: 180.0,
            lpfEnabled: false,
            lpfFrequencyHz: 12_000.0,
            makeupGainDb: 3.0
        )

        let encoded = try JSONEncoder().encode(motionParams)
        let decoded = try JSONDecoder().decode(SpatialParameters.self, from: encoded)
        #expect(decoded == motionParams)
        #expect(decoded.axis == .motion)

        // Legacy JSON without `axis` key must decode safely as `.space`.
        let legacyJSON = Data(
            """
            {
              "pan": -0.25,
              "width": 0.5,
              "mode": "cut",
              "depth": 0.8,
              "monoMonitor": true,
              "bypass": false,
              "hpfEnabled": true,
              "hpfFrequencyHz": 120.0,
              "lpfEnabled": false,
              "lpfFrequencyHz": 10000.0,
              "makeupGainDb": 2.0
            }
            """.utf8
        )
        let legacyDecoded = try JSONDecoder().decode(SpatialParameters.self, from: legacyJSON)
        #expect(legacyDecoded.axis == .space)
        #expect(legacyDecoded.mode == .cut)
        #expect(legacyDecoded.pan == -0.25)

        // Invalid `axis` string must also fall back safely to `.space`.
        let invalidAxisJSON = Data(#"{"axis":"unknown_axis","pan":0.4}"#.utf8)
        let invalidDecoded = try JSONDecoder().decode(SpatialParameters.self, from: invalidAxisJSON)
        #expect(invalidDecoded.axis == .space)
        #expect(invalidDecoded.pan == 0.4)
    }

    @Test("SpatialParameters preset helpers and equality respect axis")
    func spatialParametersPresetHelpersAndMatching() {
        let motionPreset = SpatialParameters(
            pan: 0.68,
            width: 0.68,
            mode: .isolate,
            axis: .motion,
            depth: 0.95,
            bypass: true,
            hpfEnabled: true,
            hpfFrequencyHz: 180.0
        )
        let normalized = motionPreset.normalizedForPreset
        #expect(normalized.axis == .motion)
        #expect(!normalized.bypass)

        let currentBypassedSpace = SpatialParameters(pan: 0.0, mode: .cut, axis: .space, bypass: true)
        let applied = currentBypassedSpace.applyingPresetParameters(normalized)
        #expect(applied.axis == .motion)
        #expect(applied.mode == .isolate)
        #expect(applied.bypass)

        let sameExceptAxis = SpatialParameters(
            pan: 0.68,
            width: 0.68,
            mode: .isolate,
            axis: .space,
            depth: 0.95,
            bypass: false,
            hpfEnabled: true,
            hpfFrequencyHz: 180.0
        )
        #expect(normalized.matchesAudioSettings(of: applied))
        #expect(!normalized.matchesAudioSettings(of: sameExceptAxis))
    }

    @Test("SpatialParameterStore round-trips axis flag alongside all other bit flags via seqlock")
    func parameterStoreSeqlockRoundTripsAxisFlag() {
        let store = SpatialParameterStore()

        let combinations: [(SpatialSlitAxis, SpatialIsolationMode, Bool, Bool, Bool, Bool)] = [
            (.space, .isolate, false, false, false, false),
            (.motion, .isolate, false, false, false, false),
            (.motion, .cut, true, true, true, true),
            (.space, .cut, true, false, true, false),
            (.motion, .cut, false, true, false, true),
        ]

        for (axis, mode, mono, bypass, hpf, lpf) in combinations {
            let expected = SpatialParameters(
                pan: 0.45,
                width: 0.72,
                mode: mode,
                axis: axis,
                depth: 0.9,
                monoMonitor: mono,
                bypass: bypass,
                hpfEnabled: hpf,
                hpfFrequencyHz: 200.0,
                lpfEnabled: lpf,
                lpfFrequencyHz: 9_000.0,
                makeupGainDb: 4.5
            )
            store.store(expected)
            let realtime = store.tryLoadRealtime()
            #expect(realtime == expected)
        }
    }

    // MARK: - Mono Separation, Stereo Preservation, and 2D Map

    @Test("Motion axis isolates and cuts moving burst lead against steady backing on mono input")
    func motionAxisIsolatesAndCutsMonoSignal() throws {
        let sampleRate = 44_100.0
        let fftSize = 2048
        let hopSize = 512
        let config = DSPConfiguration(fftSize: fftSize, hopSize: hopSize)

        // 2.0 s mono signal (L == R):
        // - Steady backing sine at 220 Hz for the entire duration.
        // - Moving lead burst at 1320 Hz between 1.55 s and 1.75 s (within half of the 400 ms short window
        //   so the burst remains in the foreground before being absorbed into the median background).
        let totalSamples = Int(sampleRate * 2.0)
        let burstStart = Int(sampleRate * 1.55)
        let burstEnd = Int(sampleRate * 1.75)
        let steadyFreq = 220.0
        let leadFreq = 1_320.0

        var monoInput = [Float](repeating: 0.0, count: totalSamples)
        for i in 0..<totalSamples {
            let t = Double(i) / sampleRate
            var sample = 0.35 * sin(2.0 * Double.pi * steadyFreq * t)
            if i >= burstStart && i < burstEnd {
                sample += 0.35 * sin(2.0 * Double.pi * leadFreq * t)
            }
            monoInput[i] = Float(sample)
        }

        // Measure energy across the core of the burst window (accounting for STFT latency).
        let evalStart = burstStart + fftSize + Int(sampleRate * 0.03)
        let evalEnd = burstEnd + fftSize - Int(sampleRate * 0.03)

        // Isolate lead (right side of Motion axis).
        let isolateParams = SpatialParameters(
            pan: 0.75,
            width: 0.70,
            mode: .isolate,
            axis: .motion,
            depth: 1.0
        )
        let (isoL, isoR) = try runPipeline(
            left: monoInput,
            right: monoInput,
            configuration: config,
            sampleRate: sampleRate,
            parameters: isolateParams
        )

        // Cut lead (retain steady backing).
        let cutParams = SpatialParameters(
            pan: 0.75,
            width: 0.70,
            mode: .cut,
            axis: .motion,
            depth: 1.0
        )
        let (cutL, cutR) = try runPipeline(
            left: monoInput,
            right: monoInput,
            configuration: config,
            sampleRate: sampleRate,
            parameters: cutParams
        )

        // Isolate with HPF 400 Hz further suppresses steady 220 Hz backing while preserving 1320 Hz lead.
        let isolateHPFParams = SpatialParameters(
            pan: 0.75,
            width: 0.70,
            mode: .isolate,
            axis: .motion,
            depth: 1.0,
            hpfEnabled: true,
            hpfFrequencyHz: 400.0
        )
        let (hpfL, _) = try runPipeline(
            left: monoInput,
            right: monoInput,
            configuration: config,
            sampleRate: sampleRate,
            parameters: isolateHPFParams
        )

        // Isolate with LPF 600 Hz suppresses the 1320 Hz moving burst while leaving lower frequencies intact.
        let isolateLPFParams = SpatialParameters(
            pan: 0.75,
            width: 0.70,
            mode: .isolate,
            axis: .motion,
            depth: 1.0,
            lpfEnabled: true,
            lpfFrequencyHz: 600.0
        )
        let (lpfL, _) = try runPipeline(
            left: monoInput,
            right: monoInput,
            configuration: config,
            sampleRate: sampleRate,
            parameters: isolateLPFParams
        )

        let isoSteady = toneMagnitude(isoL, start: evalStart, end: evalEnd, freqHz: steadyFreq, sampleRate: sampleRate)
        let isoLead = toneMagnitude(isoL, start: evalStart, end: evalEnd, freqHz: leadFreq, sampleRate: sampleRate)
        let cutSteady = toneMagnitude(cutL, start: evalStart, end: evalEnd, freqHz: steadyFreq, sampleRate: sampleRate)
        let cutLead = toneMagnitude(cutL, start: evalStart, end: evalEnd, freqHz: leadFreq, sampleRate: sampleRate)
        let hpfSteady = toneMagnitude(hpfL, start: evalStart, end: evalEnd, freqHz: steadyFreq, sampleRate: sampleRate)
        let hpfLead = toneMagnitude(hpfL, start: evalStart, end: evalEnd, freqHz: leadFreq, sampleRate: sampleRate)
        let lpfSteady = toneMagnitude(lpfL, start: evalStart, end: evalEnd, freqHz: steadyFreq, sampleRate: sampleRate)
        let lpfLead = toneMagnitude(lpfL, start: evalStart, end: evalEnd, freqHz: leadFreq, sampleRate: sampleRate)

        // Isolate should favor the newly appearing lead over the steady backing.
        #expect(isoLead > isoSteady * 4.0)
        // Cut should favor the steady backing over the newly appearing lead.
        #expect(cutSteady > cutLead * 2.5)
        // Adding HPF at 400 Hz should reduce the 220 Hz steady tone even further while keeping 1320 Hz intact.
        #expect(hpfSteady < isoSteady * 0.25)
        #expect(hpfLead > isoLead * 0.85)
        // Adding LPF at 600 Hz should attenuate the 1320 Hz moving burst while preserving the 220 Hz band relative to unfiltered isolate.
        #expect(lpfLead < isoLead * 0.2)
        #expect(lpfSteady >= isoSteady * 0.8)

        // Mono input must stay identical on L and R under Motion axis.
        var maxLRDiff: Float = 0.0
        for i in evalStart..<evalEnd {
            maxLRDiff = max(maxLRDiff, abs(isoL[i] - isoR[i]), abs(cutL[i] - cutR[i]))
        }
        #expect(maxLRDiff < 1e-5)
    }

    @Test("Motion axis preserves stereo panning image on stereo input")
    func motionAxisPreservesStereoImage() throws {
        let sampleRate = 48_000.0
        let config = DSPConfiguration(fftSize: 2048, hopSize: 512)
        let totalSamples = Int(sampleRate * 1.8)
        let burstStart = Int(sampleRate * 1.3)

        var left = [Float](repeating: 0.0, count: totalSamples)
        var right = [Float](repeating: 0.0, count: totalSamples)
        for i in 0..<totalSamples {
            let t = Double(i) / sampleRate
            // Panned stereo signal with fixed 3:1 L/R amplitude ratio.
            let steady = 0.25 * sin(2.0 * Double.pi * 300.0 * t)
            let burst = i >= burstStart ? 0.35 * sin(2.0 * Double.pi * 1_500.0 * t) : 0.0
            let s = steady + burst
            left[i] = Float(s * 0.9)
            right[i] = Float(s * 0.3)
        }

        let params = SpatialParameters(
            pan: 0.70,
            width: 0.70,
            mode: .isolate,
            axis: .motion,
            depth: 0.95
        )
        let (outL, outR) = try runPipeline(
            left: left,
            right: right,
            configuration: config,
            sampleRate: sampleRate,
            parameters: params
        )

        let evalStart = burstStart + config.fftSize + 2_048
        let evalEnd = totalSamples - 1_024
        let rmsL = rms(outL, start: evalStart, end: evalEnd)
        let rmsR = rms(outR, start: evalStart, end: evalEnd)
        #expect(rmsL > 0.01)
        #expect(rmsR > 0.003)

        let ratio = rmsL / rmsR
        #expect(abs(ratio - 3.0) < 0.05)
    }

    @Test("SpatialSpectrumAnalyzer projects mono burst energy to the right side under Motion axis")
    func spectrumAnalyzerReflectsMotionAxisDistribution() throws {
        let sampleRate = 44_100.0
        let config = DSPConfiguration(fftSize: 2048, hopSize: 512)
        let totalSamples = Int(sampleRate * 1.85)
        let burstStart = Int(sampleRate * 1.50)

        var mono = [Float](repeating: 0.0, count: totalSamples)
        for i in 0..<totalSamples {
            let t = Double(i) / sampleRate
            var sample = 0.30 * sin(2.0 * Double.pi * 220.0 * t)
            if i >= burstStart {
                sample += 0.45 * sin(2.0 * Double.pi * 1_500.0 * t)
            }
            mono[i] = Float(sample)
        }

        let spectrumBuffer = SpatialSpectrumBuffer()
        spectrumBuffer.setConsumerActive(true)
        let analyzer = SpatialSpectrumAnalyzer(
            fftSize: config.fftSize,
            sampleRate: sampleRate,
            buffer: spectrumBuffer
        )
        let parameterStore = SpatialParameterStore(
            initial: SpatialParameters(pan: 0.0, width: 0.5, mode: .isolate, axis: .motion, depth: 0.0)
        )
        let processor = SpatialIsolationProcessor(
            parameterStore: parameterStore,
            smoothingFactor: 1.0,
            spectrumAnalyzer: analyzer,
            fftSize: config.fftSize
        )
        let pipeline = try StereoSTFTPipeline(
            configuration: config,
            sampleRate: sampleRate,
            spectralProcessor: processor
        )

        var outL = [Float](repeating: 0.0, count: totalSamples)
        var outR = [Float](repeating: 0.0, count: totalSamples)
        mono.withUnsafeBufferPointer { inPtr in
            outL.withUnsafeMutableBufferPointer { lOut in
                outR.withUnsafeMutableBufferPointer { rOut in
                    pipeline.process(
                        inputLeft: inPtr.baseAddress!,
                        inputRight: inPtr.baseAddress!,
                        outputLeft: lOut.baseAddress!,
                        outputRight: rOut.baseAddress!,
                        frameCount: totalSamples
                    )
                }
            }
        }

        let snapshot = spectrumBuffer.latestSnapshot()
        #expect(!snapshot.isSilent)

        let gridConfig = snapshot.configuration
        guard let leadBand = gridConfig.bandIndex(forFrequencyHz: 1_500.0),
            let steadyBand = gridConfig.bandIndex(forFrequencyHz: 220.0)
        else {
            Issue.record("Expected valid band indices for 220 Hz and 1500 Hz")
            return
        }

        let centerCol = gridConfig.panColumns / 2
        var leadRightEnergy: Float = 0.0
        var leadLeftEnergy: Float = 0.0
        for col in 0..<gridConfig.panColumns {
            let v = snapshot.value(panIndex: col, bandIndex: leadBand)
            if col > centerCol + 3 {
                leadRightEnergy += v
            } else if col < centerCol - 3 {
                leadLeftEnergy += v
            }
        }

        // Steady 220 Hz band should peak near center (0 dB ratio), while newly appearing 1500 Hz
        // burst should concentrate strongly on the right (Lead) side.
        #expect(leadRightEnergy > leadLeftEnergy * 3.0)
        #expect(leadRightEnergy > 0.3)

        var steadyPeakCol = 0
        var steadyPeakVal: Float = -1.0
        for col in 0..<gridConfig.panColumns {
            let v = snapshot.value(panIndex: col, bandIndex: steadyBand)
            if v > steadyPeakVal {
                steadyPeakVal = v
                steadyPeakCol = col
            }
        }
        #expect(abs(steadyPeakCol - centerCol) <= 4)

        // Switch back to Space axis and confirm the mono burst projects back to the center column.
        parameterStore.update { $0.axis = .space }
        let tailCount = config.hopSize * 12
        var tailMono = [Float](repeating: 0.0, count: tailCount)
        for i in 0..<tailCount {
            let t = Double(totalSamples + i) / sampleRate
            tailMono[i] = Float(0.30 * sin(2.0 * Double.pi * 220.0 * t) + 0.45 * sin(2.0 * Double.pi * 1_500.0 * t))
        }
        var tailOutL = [Float](repeating: 0.0, count: tailCount)
        var tailOutR = [Float](repeating: 0.0, count: tailCount)
        tailMono.withUnsafeBufferPointer { inPtr in
            tailOutL.withUnsafeMutableBufferPointer { lOut in
                tailOutR.withUnsafeMutableBufferPointer { rOut in
                    pipeline.process(
                        inputLeft: inPtr.baseAddress!,
                        inputRight: inPtr.baseAddress!,
                        outputLeft: lOut.baseAddress!,
                        outputRight: rOut.baseAddress!,
                        frameCount: tailCount
                    )
                }
            }
        }

        let spaceSnapshot = spectrumBuffer.latestSnapshot()
        var spaceLeadPeakCol = 0
        var spaceLeadPeakVal: Float = -1.0
        for col in 0..<gridConfig.panColumns {
            let v = spaceSnapshot.value(panIndex: col, bandIndex: leadBand)
            if v > spaceLeadPeakVal {
                spaceLeadPeakVal = v
                spaceLeadPeakCol = col
            }
        }
        #expect(spaceLeadPeakVal > 0.1)
        #expect(abs(spaceLeadPeakCol - centerCol) <= 2)
    }

    @Test("Switching between Space and Motion axes in real time stays finite and click-free")
    func realtimeAxisSwitchingIsSmoothAndFinite() throws {
        let sampleRate = 48_000.0
        let config = DSPConfiguration(fftSize: 2048, hopSize: 512)
        let blockSize = 512
        let totalBlocks = 40

        let store = SpatialParameterStore(
            initial: SpatialParameters(pan: 0.6, width: 0.65, mode: .isolate, axis: .space, depth: 0.95)
        )
        let processor = SpatialIsolationProcessor(
            parameterStore: store,
            smoothingFactor: SpatialIsolationProcessor.defaultSmoothingFactor,
            fftSize: config.fftSize
        )
        let pipeline = try StereoSTFTPipeline(
            configuration: config,
            sampleRate: sampleRate,
            spectralProcessor: processor
        )

        var outL = [Float](repeating: 0.0, count: totalBlocks * blockSize)
        var outR = [Float](repeating: 0.0, count: totalBlocks * blockSize)
        var inL = [Float](repeating: 0.0, count: blockSize)
        var inR = [Float](repeating: 0.0, count: blockSize)

        for block in 0..<totalBlocks {
            if block == 15 {
                store.update { $0.axis = .motion }
            } else if block == 28 {
                store.update { $0.axis = .space }
            }

            let baseSample = block * blockSize
            for i in 0..<blockSize {
                let t = Double(baseSample + i) / sampleRate
                let s = Float(0.4 * sin(2.0 * Double.pi * 440.0 * t))
                inL[i] = s
                inR[i] = s
            }

            inL.withUnsafeBufferPointer { lIn in
                inR.withUnsafeBufferPointer { rIn in
                    outL.withUnsafeMutableBufferPointer { lOut in
                        outR.withUnsafeMutableBufferPointer { rOut in
                            pipeline.process(
                                inputLeft: lIn.baseAddress!,
                                inputRight: rIn.baseAddress!,
                                outputLeft: lOut.baseAddress!.advanced(by: baseSample),
                                outputRight: rOut.baseAddress!.advanced(by: baseSample),
                                frameCount: blockSize
                            )
                        }
                    }
                }
            }
        }

        // Verify all outputs are finite and bounded without large single-sample click discontinuities.
        var maxDelta: Float = 0.0
        for i in 1..<outL.count {
            #expect(outL[i].isFinite)
            #expect(outR[i].isFinite)
            #expect(abs(outL[i]) <= 1.0)
            #expect(abs(outR[i]) <= 1.0)
            maxDelta = max(maxDelta, abs(outL[i] - outL[i - 1]), abs(outR[i] - outR[i - 1]))
        }
        // For a 440 Hz sine at 0.4 amplitude, max natural sample delta is ~0.023; clicks would spike >> 0.2.
        #expect(maxDelta < 0.15)
    }

    // MARK: - Direct MotionAxisEstimator Invariants & Edge Cases

    @Test(
        "MotionAxisEstimator maintains finite bounded coordinates across onset, drop, duplicates, and non-finite inputs"
    )
    func estimatorHandlesOnsetDropDuplicatesAndNonFiniteInputs() {
        let binCount = 8
        let estimator = MotionAxisEstimator(maxBinCount: binCount)

        let lRe = UnsafeMutablePointer<Float>.allocate(capacity: binCount)
        let lIm = UnsafeMutablePointer<Float>.allocate(capacity: binCount)
        let rRe = UnsafeMutablePointer<Float>.allocate(capacity: binCount)
        let rIm = UnsafeMutablePointer<Float>.allocate(capacity: binCount)
        defer {
            lRe.deallocate()
            lIm.deallocate()
            rRe.deallocate()
            rIm.deallocate()
        }

        func feedUniform(real: Float, imag: Float = 0.0, hopSize: Int = 512, sampleRate: Double = 48_000.0) {
            for b in 0..<binCount {
                lRe[b] = real
                lIm[b] = imag
                rRe[b] = real
                rIm[b] = imag
            }
            let spectrum = StereoSpectrumBuffers(
                binCount: binCount,
                fftSize: hopSize * 4,
                hopSize: hopSize,
                sampleRate: sampleRate,
                leftReal: lRe,
                leftImag: lIm,
                rightReal: rRe,
                rightImag: rIm
            )
            estimator.update(from: spectrum)
        }

        // Seed steady baseline with duplicate values so median stays flat at amplitude 0.1.
        for _ in 0..<6 {
            feedUniform(real: 0.1)
        }
        #expect(abs(estimator.coordinate(at: 3)) < 0.05)

        // Sudden huge burst should drive coordinate strongly positive and clamp to +1.0 (positive saturation).
        for _ in 0..<8 {
            feedUniform(real: 100.0)
        }
        let onsetCoord = estimator.coordinate(at: 3)
        #expect(onsetCoord > 0.5)
        #expect(onsetCoord <= 1.0)

        // Reset and seed a high baseline (fills the causal dual median windows with 200.0).
        estimator.reset()
        feedUniform(real: 10.0)
        // Mild drop exercises the smooth negative tanh branch without hitting the -1.0 clamp.
        feedUniform(real: 5.0)
        feedUniform(real: 5.0)
        let mildDropCoord = estimator.coordinate(at: 3)
        #expect(mildDropCoord < 0.0 && mildDropCoord > -1.0)
        // Continue ramping down monotonically to near-silence to exercise the -1.0 saturation clamp.
        for step in stride(from: 10, through: 1, by: -1) {
            feedUniform(real: Float(step) * 0.1)
        }
        for _ in 0..<40 {
            feedUniform(real: 1e-4)
        }
        let dropCoord = estimator.coordinate(at: 3)
        #expect(dropCoord < -0.3)
        #expect(dropCoord >= -1.0)

        // Mix NaN, +Inf, -Inf, and exact silence; all outputs must remain finite in [-1.0, +1.0].
        for b in 0..<binCount {
            switch b % 4 {
            case 0:
                lRe[b] = .nan
                lIm[b] = 0.0
            case 1:
                lRe[b] = .infinity
                lIm[b] = 0.0
            case 2:
                lRe[b] = -.infinity
                lIm[b] = 0.0
            default:
                lRe[b] = 0.0
                lIm[b] = 0.0
            }
            rRe[b] = 0.0
            rIm[b] = 0.0
        }
        let badSpectrum = StereoSpectrumBuffers(
            binCount: binCount,
            fftSize: 2048,
            hopSize: 512,
            sampleRate: 48_000.0,
            leftReal: lRe,
            leftImag: lIm,
            rightReal: rRe,
            rightImag: rIm
        )
        estimator.update(from: badSpectrum)
        for b in 0..<binCount {
            let c = estimator.coordinate(at: b)
            #expect(c.isFinite)
            #expect(c >= -1.0 && c <= 1.0)
        }

        // Pure silence after reset should yield exactly 0.0.
        estimator.reset()
        for _ in 0..<4 {
            feedUniform(real: 0.0)
        }
        #expect(estimator.coordinate(at: 0) == 0.0)
        #expect(estimator.coordinate(at: binCount - 1) == 0.0)
    }

    @Test("MotionAxisEstimator handles low-latency, 96 kHz, invalid timing, empty bins, and out-of-range lookups")
    func estimatorTimingAndBoundaryPaths() {
        let binCount = 6
        let estimator = MotionAxisEstimator(maxBinCount: binCount)

        let lRe = UnsafeMutablePointer<Float>.allocate(capacity: binCount)
        let lIm = UnsafeMutablePointer<Float>.allocate(capacity: binCount)
        let rRe = UnsafeMutablePointer<Float>.allocate(capacity: binCount)
        let rIm = UnsafeMutablePointer<Float>.allocate(capacity: binCount)
        defer {
            lRe.deallocate()
            lIm.deallocate()
            rRe.deallocate()
            rIm.deallocate()
        }
        for b in 0..<binCount {
            lRe[b] = 0.2
            lIm[b] = 0.0
            rRe[b] = 0.2
            rIm[b] = 0.0
        }

        // Low-latency 48 kHz / 256-sample hop requires the expanded short/long window bounds (75 / 225).
        let lowLatencySpectrum = StereoSpectrumBuffers(
            binCount: binCount,
            fftSize: 1024,
            hopSize: 256,
            sampleRate: 48_000.0,
            leftReal: lRe,
            leftImag: lIm,
            rightReal: rRe,
            rightImag: rIm
        )
        estimator.update(from: lowLatencySpectrum)
        #expect(estimator.activeCount == binCount)
        #expect(estimator.coordinate(at: 2) == 0.0)

        // Burst after steady frames at 48 kHz / 256 hop must yield positive finite motion coordinate.
        for b in 0..<binCount {
            lRe[b] = 2.0
            rRe[b] = 2.0
        }
        for _ in 0..<4 {
            estimator.update(from: lowLatencySpectrum)
        }
        let lowLatencyBurst = estimator.coordinate(at: 2)
        #expect(lowLatencyBurst.isFinite && lowLatencyBurst > 0.3)

        // 44.1 kHz / 512-sample hop changes hopDuration (5.33 ms -> 11.6 ms), re-initializing windows to 0.0.
        let standard44kSpectrum = StereoSpectrumBuffers(
            binCount: binCount,
            fftSize: 2048,
            hopSize: 512,
            sampleRate: 44_100.0,
            leftReal: lRe,
            leftImag: lIm,
            rightReal: rRe,
            rightImag: rIm
        )
        estimator.update(from: standard44kSpectrum)
        #expect(estimator.activeCount == binCount)
        #expect(estimator.coordinate(at: 2) == 0.0)

        // 96 kHz / 512-sample standard hop changes hopDuration again (11.6 ms -> 5.33 ms) and re-initializes cleanly.
        let highRateSpectrum = StereoSpectrumBuffers(
            binCount: binCount,
            fftSize: 2048,
            hopSize: 512,
            sampleRate: 96_000.0,
            leftReal: lRe,
            leftImag: lIm,
            rightReal: rRe,
            rightImag: rIm
        )
        estimator.update(from: highRateSpectrum)
        #expect(estimator.activeCount == binCount)
        #expect(estimator.coordinate(at: 2) == 0.0)

        // Invalid hopSize/sampleRate triggers safe default timing fallback.
        let invalidTimingSpectrum = StereoSpectrumBuffers(
            binCount: binCount,
            fftSize: 2048,
            hopSize: 0,
            sampleRate: .nan,
            leftReal: lRe,
            leftImag: lIm,
            rightReal: rRe,
            rightImag: rIm
        )
        estimator.update(from: invalidTimingSpectrum)
        #expect(estimator.activeCount == binCount)
        #expect(estimator.coordinate(at: 0).isFinite)

        // Empty binCount sets activeCount to 0 without crashing.
        let emptySpectrum = StereoSpectrumBuffers(
            binCount: 0,
            fftSize: 2048,
            hopSize: 512,
            sampleRate: 48_000.0,
            leftReal: lRe,
            leftImag: lIm,
            rightReal: rRe,
            rightImag: rIm
        )
        estimator.update(from: emptySpectrum)
        #expect(estimator.activeCount == 0)

        // Out-of-range coordinate lookups return 0.0 safely.
        #expect(estimator.coordinate(at: -1) == 0.0)
        #expect(estimator.coordinate(at: binCount) == 0.0)
        #expect(estimator.coordinate(at: estimator.capacity) == 0.0)
    }

    @Test("SpatialSpectrumAnalyzer guards against non-finite external motion coordinates")
    func spectrumAnalyzerGuardsNonFiniteMotionCoordinates() {
        let sampleRate = 48_000.0
        let fftSize = 2048
        let binCount = fftSize / 2 + 1
        let spectrumBuffer = SpatialSpectrumBuffer()
        spectrumBuffer.setConsumerActive(true)
        let analyzer = SpatialSpectrumAnalyzer(
            fftSize: fftSize,
            sampleRate: sampleRate,
            buffer: spectrumBuffer,
            attackFactor: 1.0,
            releaseFactor: 1.0
        )

        let lRe = UnsafeMutablePointer<Float>.allocate(capacity: binCount)
        let lIm = UnsafeMutablePointer<Float>.allocate(capacity: binCount)
        let rRe = UnsafeMutablePointer<Float>.allocate(capacity: binCount)
        let rIm = UnsafeMutablePointer<Float>.allocate(capacity: binCount)
        let coords = UnsafeMutablePointer<Float>.allocate(capacity: binCount)
        defer {
            lRe.deallocate()
            lIm.deallocate()
            rRe.deallocate()
            rIm.deallocate()
            coords.deallocate()
        }

        for b in 0..<binCount {
            lRe[b] = 10.0
            lIm[b] = 0.0
            rRe[b] = 10.0
            rIm[b] = 0.0
            switch b % 3 {
            case 0:
                coords[b] = .nan
            case 1:
                coords[b] = .infinity
            default:
                coords[b] = -.infinity
            }
        }

        let spectrum = StereoSpectrumBuffers(
            binCount: binCount,
            fftSize: fftSize,
            hopSize: 512,
            sampleRate: sampleRate,
            leftReal: lRe,
            leftImag: lIm,
            rightReal: rRe,
            rightImag: rIm
        )
        analyzer.analyze(
            spectrum,
            motionCoordinates: UnsafePointer(coords),
            motionBinCount: binCount,
            axis: .motion
        )

        let snapshot = spectrumBuffer.latestSnapshot()
        #expect(!snapshot.isSilent)
        // Non-finite coordinates must fall back to 0.0 (center column) without trapping.
        let centerCol = snapshot.configuration.panColumns / 2
        if let midBand = snapshot.configuration.bandIndex(forFrequencyHz: 1_000.0) {
            #expect(snapshot.value(panIndex: centerCol, bandIndex: midBand) > 0.0)
        } else {
            Issue.record("Expected valid band index for 1000 Hz")
        }
    }

    // MARK: - Helpers

    private func runPipeline(
        left: [Float],
        right: [Float],
        configuration: DSPConfiguration,
        sampleRate: Double,
        parameters: SpatialParameters
    ) throws -> ([Float], [Float]) {
        let processor = SpatialIsolationProcessor(
            parameters: parameters,
            smoothingFactor: 1.0,
            fftSize: configuration.fftSize
        )
        let pipeline = try StereoSTFTPipeline(
            configuration: configuration,
            sampleRate: sampleRate,
            spectralProcessor: processor
        )
        var outL = [Float](repeating: 0.0, count: left.count)
        var outR = [Float](repeating: 0.0, count: right.count)
        left.withUnsafeBufferPointer { lIn in
            right.withUnsafeBufferPointer { rIn in
                outL.withUnsafeMutableBufferPointer { lOut in
                    outR.withUnsafeMutableBufferPointer { rOut in
                        pipeline.process(
                            inputLeft: lIn.baseAddress!,
                            inputRight: rIn.baseAddress!,
                            outputLeft: lOut.baseAddress!,
                            outputRight: rOut.baseAddress!,
                            frameCount: left.count
                        )
                    }
                }
            }
        }
        return (outL, outR)
    }

    private func toneMagnitude(
        _ samples: [Float],
        start: Int,
        end: Int,
        freqHz: Double,
        sampleRate: Double
    ) -> Double {
        let count = max(1, end - start)
        var re = 0.0
        var im = 0.0
        let omega = 2.0 * Double.pi * freqHz / sampleRate
        for i in start..<end {
            let angle = omega * Double(i)
            let s = Double(samples[i])
            re += s * cos(angle)
            im -= s * sin(angle)
        }
        return 2.0 * hypot(re, im) / Double(count)
    }

    private func rms(_ samples: [Float], start: Int, end: Int) -> Double {
        let count = max(1, end - start)
        var sum = 0.0
        for i in start..<end {
            let v = Double(samples[i])
            sum += v * v
        }
        return sqrt(sum / Double(count))
    }
}
