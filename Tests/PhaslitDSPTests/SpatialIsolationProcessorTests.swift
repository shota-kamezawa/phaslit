import Foundation
import Testing

@testable import PhaslitDSP

@Suite("SpatialIsolationProcessor Tests")
struct SpatialIsolationProcessorTests {
    private static let sampleRate = 48_000.0

    private struct PannedTone {
        let label: String
        let pan: Float
        let frequencyHz: Double
        let amplitude: Float
    }

    /// Five distinct tones distributed across the stereo panorama:
    /// hard left (-1.0), mid-left (-0.5), center (0.0), mid-right (+0.5), and hard right (+1.0).
    private static let fivePositionTones: [PannedTone] = [
        PannedTone(label: "hard-left", pan: -1.0, frequencyHz: 400.0, amplitude: 0.18),
        PannedTone(label: "mid-left", pan: -0.5, frequencyHz: 950.0, amplitude: 0.18),
        PannedTone(label: "center", pan: 0.0, frequencyHz: 1_850.0, amplitude: 0.18),
        PannedTone(label: "mid-right", pan: 0.5, frequencyHz: 3_250.0, amplitude: 0.18),
        PannedTone(label: "hard-right", pan: 1.0, frequencyHz: 5_600.0, amplitude: 0.18),
    ]

    @Test("Isolate mode extracts each of the five stereo positions while strongly attenuating others")
    func isolateFiveStereoPositions() throws {
        let totalFrames = 24_576
        let (inLeft, inRight) = synthesizeStereoScene(tones: Self.fivePositionTones, frameCount: totalFrames)
        let steadyRange = 4_096..<(totalFrames - 2_048)

        let baselinePowers = Self.fivePositionTones.map { tone in
            stereoTonePower(
                left: inLeft,
                right: inRight,
                frequencyHz: tone.frequencyHz,
                range: steadyRange
            )
        }

        for (targetIndex, targetTone) in Self.fivePositionTones.enumerated() {
            let processor = SpatialIsolationProcessor(
                parameters: SpatialParameters(
                    pan: targetTone.pan,
                    width: 0.30,
                    mode: .isolate,
                    depth: 1.0,
                    monoMonitor: false,
                    bypass: false
                )
            )
            let pipeline = try StereoSTFTPipeline(spectralProcessor: processor)
            let (outLeft, outRight) = runPipeline(pipeline, left: inLeft, right: inRight, blockSize: 512)

            for (index, tone) in Self.fivePositionTones.enumerated() {
                let outputPower = stereoTonePower(
                    left: outLeft,
                    right: outRight,
                    frequencyHz: tone.frequencyHz,
                    range: steadyRange
                )
                let gainDB = powerRatioDB(outputPower, reference: baselinePowers[index])

                if index == targetIndex {
                    #expect(abs(gainDB) < 0.5, "Target \(targetTone.label) should be preserved (got \(gainDB) dB)")
                } else {
                    #expect(
                        gainDB < -25.0,
                        "Non-target \(tone.label) should be attenuated when isolating \(targetTone.label) (got \(gainDB) dB)"
                    )
                }
            }

            // Verify the extracted target retains its original stereo left/right balance.
            let outLeftPower = monoTonePower(
                samples: outLeft,
                frequencyHz: targetTone.frequencyHz,
                range: steadyRange
            )
            let outRightPower = monoTonePower(
                samples: outRight,
                frequencyHz: targetTone.frequencyHz,
                range: steadyRange
            )
            if targetTone.pan == -1.0 {
                #expect(powerRatioDB(outRightPower, reference: outLeftPower) < -50.0)
            } else if targetTone.pan == 1.0 {
                #expect(powerRatioDB(outLeftPower, reference: outRightPower) < -50.0)
            } else if targetTone.pan == 0.0 {
                #expect(abs(powerRatioDB(outLeftPower, reference: outRightPower)) < 0.2)
            } else if targetTone.pan < 0.0 {
                #expect(outLeftPower > outRightPower * 4.0)
            } else {
                #expect(outRightPower > outLeftPower * 4.0)
            }
        }
    }

    @Test("Cut mode attenuates each of the five stereo positions while preserving others")
    func cutFiveStereoPositions() throws {
        let totalFrames = 24_576
        let (inLeft, inRight) = synthesizeStereoScene(tones: Self.fivePositionTones, frameCount: totalFrames)
        let steadyRange = 4_096..<(totalFrames - 2_048)

        let baselinePowers = Self.fivePositionTones.map { tone in
            stereoTonePower(
                left: inLeft,
                right: inRight,
                frequencyHz: tone.frequencyHz,
                range: steadyRange
            )
        }

        for (targetIndex, targetTone) in Self.fivePositionTones.enumerated() {
            let processor = SpatialIsolationProcessor(
                parameters: SpatialParameters(
                    pan: targetTone.pan,
                    width: 0.30,
                    mode: .cut,
                    depth: 1.0,
                    monoMonitor: false,
                    bypass: false
                )
            )
            let pipeline = try StereoSTFTPipeline(spectralProcessor: processor)
            let (outLeft, outRight) = runPipeline(pipeline, left: inLeft, right: inRight, blockSize: 512)

            for (index, tone) in Self.fivePositionTones.enumerated() {
                let outputPower = stereoTonePower(
                    left: outLeft,
                    right: outRight,
                    frequencyHz: tone.frequencyHz,
                    range: steadyRange
                )
                let gainDB = powerRatioDB(outputPower, reference: baselinePowers[index])

                if index == targetIndex {
                    #expect(gainDB < -30.0, "Target \(targetTone.label) should be cut (got \(gainDB) dB)")
                } else {
                    #expect(
                        abs(gainDB) < 0.5,
                        "Non-target \(tone.label) should be preserved when cutting \(targetTone.label) (got \(gainDB) dB)"
                    )
                }
            }
        }
    }

    @Test("Phase difference separates in-phase center from anti-phase side components of equal L/R magnitude")
    func phaseDifferenceSeparatesInPhaseCenterFromAntiPhaseSide() throws {
        let totalFrames = 24_576
        let inPhaseFreq = 1_200.0
        let antiPhaseFreq = 2_800.0
        let steadyRange = 4_096..<(totalFrames - 2_048)

        var inLeft = [Float](repeating: 0, count: totalFrames)
        var inRight = [Float](repeating: 0, count: totalFrames)
        for index in 0..<totalFrames {
            let t = Double(index) / Self.sampleRate
            let inPhase = Float(0.35 * sin(2.0 * Double.pi * inPhaseFreq * t))
            let antiPhase = Float(0.35 * sin(2.0 * Double.pi * antiPhaseFreq * t))
            inLeft[index] = inPhase + antiPhase
            inRight[index] = inPhase - antiPhase
        }

        let baseInPhase = stereoTonePower(left: inLeft, right: inRight, frequencyHz: inPhaseFreq, range: steadyRange)
        let baseAntiPhase = stereoTonePower(
            left: inLeft,
            right: inRight,
            frequencyHz: antiPhaseFreq,
            range: steadyRange
        )

        // Center isolate: retain in-phase center, reject anti-phase side.
        let isolateProcessor = SpatialIsolationProcessor(
            parameters: SpatialParameters(pan: 0.0, width: 0.35, mode: .isolate, depth: 1.0)
        )
        let isolatePipeline = try StereoSTFTPipeline(spectralProcessor: isolateProcessor)
        let (isoL, isoR) = runPipeline(isolatePipeline, left: inLeft, right: inRight, blockSize: 512)
        let isoInPhaseDB = powerRatioDB(
            stereoTonePower(left: isoL, right: isoR, frequencyHz: inPhaseFreq, range: steadyRange),
            reference: baseInPhase
        )
        let isoAntiPhaseDB = powerRatioDB(
            stereoTonePower(left: isoL, right: isoR, frequencyHz: antiPhaseFreq, range: steadyRange),
            reference: baseAntiPhase
        )
        #expect(abs(isoInPhaseDB) < 0.5)
        #expect(isoAntiPhaseDB < -35.0)

        // Center cut: reject in-phase center, preserve anti-phase side.
        let cutProcessor = SpatialIsolationProcessor(
            parameters: SpatialParameters(pan: 0.0, width: 0.35, mode: .cut, depth: 1.0)
        )
        let cutPipeline = try StereoSTFTPipeline(spectralProcessor: cutProcessor)
        let (cutL, cutR) = runPipeline(cutPipeline, left: inLeft, right: inRight, blockSize: 512)
        let cutInPhaseDB = powerRatioDB(
            stereoTonePower(left: cutL, right: cutR, frequencyHz: inPhaseFreq, range: steadyRange),
            reference: baseInPhase
        )
        let cutAntiPhaseDB = powerRatioDB(
            stereoTonePower(left: cutL, right: cutR, frequencyHz: antiPhaseFreq, range: steadyRange),
            reference: baseAntiPhase
        )
        #expect(cutInPhaseDB < -35.0)
        #expect(abs(cutAntiPhaseDB) < 0.5)
    }

    @Test("Width parameter controls spatial selectivity monotonically")
    func widthControlsSelectivity() throws {
        let totalFrames = 24_576
        let (inLeft, inRight) = synthesizeStereoScene(tones: Self.fivePositionTones, frameCount: totalFrames)
        let steadyRange = 4_096..<(totalFrames - 2_048)

        let centerTone = Self.fivePositionTones[2]
        let midLeftTone = Self.fivePositionTones[1]
        let baseCenter = stereoTonePower(
            left: inLeft,
            right: inRight,
            frequencyHz: centerTone.frequencyHz,
            range: steadyRange
        )
        let baseMidLeft = stereoTonePower(
            left: inLeft,
            right: inRight,
            frequencyHz: midLeftTone.frequencyHz,
            range: steadyRange
        )

        let widths: [Float] = [0.25, 0.70, 1.40]
        var midLeftGainsDB: [Double] = []

        for width in widths {
            let processor = SpatialIsolationProcessor(
                parameters: SpatialParameters(pan: 0.0, width: width, mode: .isolate, depth: 1.0)
            )
            let pipeline = try StereoSTFTPipeline(spectralProcessor: processor)
            let (outL, outR) = runPipeline(pipeline, left: inLeft, right: inRight, blockSize: 512)

            let centerDB = powerRatioDB(
                stereoTonePower(left: outL, right: outR, frequencyHz: centerTone.frequencyHz, range: steadyRange),
                reference: baseCenter
            )
            let midLeftDB = powerRatioDB(
                stereoTonePower(left: outL, right: outR, frequencyHz: midLeftTone.frequencyHz, range: steadyRange),
                reference: baseMidLeft
            )

            #expect(abs(centerDB) < 0.5)
            midLeftGainsDB.append(midLeftDB)
        }

        // Wider mask admits progressively more energy from neighboring mid-left position.
        #expect(midLeftGainsDB[0] < -25.0)
        #expect(midLeftGainsDB[0] < midLeftGainsDB[1] - 10.0)
        #expect(midLeftGainsDB[1] < midLeftGainsDB[2] - 3.0)
    }

    @Test("Depth parameter blends smoothly between dry (0.0), partial (0.5), and full mask (1.0)")
    func depthControlsAttenuationStrength() throws {
        let totalFrames = 24_576
        let (inLeft, inRight) = synthesizeStereoScene(tones: Self.fivePositionTones, frameCount: totalFrames)
        let steadyRange = 4_096..<(totalFrames - 2_048)

        let hardLeftTone = Self.fivePositionTones[0]
        let hardRightTone = Self.fivePositionTones[4]
        let baseLeft = stereoTonePower(
            left: inLeft,
            right: inRight,
            frequencyHz: hardLeftTone.frequencyHz,
            range: steadyRange
        )
        let baseRight = stereoTonePower(
            left: inLeft,
            right: inRight,
            frequencyHz: hardRightTone.frequencyHz,
            range: steadyRange
        )

        // Depth == 0.0 must match original input exactly (perfect reconstruction).
        let dryProcessor = SpatialIsolationProcessor(
            parameters: SpatialParameters(pan: -1.0, width: 0.30, mode: .isolate, depth: 0.0)
        )
        let dryPipeline = try StereoSTFTPipeline(spectralProcessor: dryProcessor)
        let (dryL, dryR) = runPipeline(dryPipeline, left: inLeft, right: inRight, blockSize: 512)
        let compared = totalFrames - dryPipeline.latencySamples
        #expect(
            maxAbsoluteError(expected: inLeft, actual: dryL, delay: dryPipeline.latencySamples, count: compared) < 1e-5)
        #expect(
            maxAbsoluteError(expected: inRight, actual: dryR, delay: dryPipeline.latencySamples, count: compared) < 1e-5
        )

        // Isolate hard-left with depth == 0.5: target stays ~0 dB, far right attenuates to ~-6.02 dB.
        let halfIsolate = SpatialIsolationProcessor(
            parameters: SpatialParameters(pan: -1.0, width: 0.30, mode: .isolate, depth: 0.5)
        )
        let halfIsoPipeline = try StereoSTFTPipeline(spectralProcessor: halfIsolate)
        let (halfIsoL, halfIsoR) = runPipeline(halfIsoPipeline, left: inLeft, right: inRight, blockSize: 512)
        let halfIsoTargetDB = powerRatioDB(
            stereoTonePower(left: halfIsoL, right: halfIsoR, frequencyHz: hardLeftTone.frequencyHz, range: steadyRange),
            reference: baseLeft
        )
        let halfIsoFarDB = powerRatioDB(
            stereoTonePower(
                left: halfIsoL, right: halfIsoR, frequencyHz: hardRightTone.frequencyHz, range: steadyRange),
            reference: baseRight
        )
        #expect(abs(halfIsoTargetDB) < 0.5)
        #expect(abs(halfIsoFarDB - (-6.02)) < 0.5)

        // Cut hard-left with depth == 0.5: target attenuates to ~-6.02 dB, far right stays ~0 dB.
        let halfCut = SpatialIsolationProcessor(
            parameters: SpatialParameters(pan: -1.0, width: 0.30, mode: .cut, depth: 0.5)
        )
        let halfCutPipeline = try StereoSTFTPipeline(spectralProcessor: halfCut)
        let (halfCutL, halfCutR) = runPipeline(halfCutPipeline, left: inLeft, right: inRight, blockSize: 512)
        let halfCutTargetDB = powerRatioDB(
            stereoTonePower(left: halfCutL, right: halfCutR, frequencyHz: hardLeftTone.frequencyHz, range: steadyRange),
            reference: baseLeft
        )
        let halfCutFarDB = powerRatioDB(
            stereoTonePower(
                left: halfCutL, right: halfCutR, frequencyHz: hardRightTone.frequencyHz, range: steadyRange),
            reference: baseRight
        )
        #expect(abs(halfCutTargetDB - (-6.02)) < 0.5)
        #expect(abs(halfCutFarDB) < 0.5)
    }

    @Test("Mono monitor sums processed stereo output equally to both ears while preserving isolation")
    func monoMonitorSumsProcessedOutputToBothChannels() throws {
        let totalFrames = 24_576
        let (inLeft, inRight) = synthesizeStereoScene(tones: Self.fivePositionTones, frameCount: totalFrames)
        let steadyRange = 4_096..<(totalFrames - 2_048)

        let hardLeftTone = Self.fivePositionTones[0]
        let hardRightTone = Self.fivePositionTones[4]
        let baseLeftChannel = monoTonePower(
            samples: inLeft,
            frequencyHz: hardLeftTone.frequencyHz,
            range: steadyRange
        )

        let processor = SpatialIsolationProcessor(
            parameters: SpatialParameters(
                pan: -1.0,
                width: 0.30,
                mode: .isolate,
                depth: 1.0,
                monoMonitor: true,
                bypass: false
            )
        )
        let pipeline = try StereoSTFTPipeline(spectralProcessor: processor)
        let (outL, outR) = runPipeline(pipeline, left: inLeft, right: inRight, blockSize: 512)

        // Both output channels must be identical sample-for-sample.
        var maxChannelDiff: Float = 0
        for index in steadyRange {
            maxChannelDiff = max(maxChannelDiff, abs(outL[index] - outR[index]))
        }
        #expect(maxChannelDiff < 1e-5)

        // Hard-left target is summed (L + 0) * 0.5 == 0.5 * L (-6.02 dB per ear) into both ears.
        let outLeftTargetDB = powerRatioDB(
            monoTonePower(samples: outL, frequencyHz: hardLeftTone.frequencyHz, range: steadyRange),
            reference: baseLeftChannel
        )
        let outRightTargetDB = powerRatioDB(
            monoTonePower(samples: outR, frequencyHz: hardLeftTone.frequencyHz, range: steadyRange),
            reference: baseLeftChannel
        )
        #expect(abs(outLeftTargetDB - (-6.02)) < 0.5)
        #expect(abs(outRightTargetDB - (-6.02)) < 0.5)

        // Hard-right non-target remains strongly suppressed in the mono-monitored output.
        let outRightRejectionDB = powerRatioDB(
            monoTonePower(samples: outL, frequencyHz: hardRightTone.frequencyHz, range: steadyRange),
            reference: baseLeftChannel
        )
        #expect(outRightRejectionDB < -40.0)
    }

    @Test("Bypass passes stereo input through unmodified even with active mask and monoMonitor")
    func bypassPassesInputUnmodified() throws {
        let totalFrames = 16_384
        let (inLeft, inRight) = synthesizeStereoScene(tones: Self.fivePositionTones, frameCount: totalFrames)

        let processor = SpatialIsolationProcessor(
            parameters: SpatialParameters(
                pan: -1.0,
                width: 0.20,
                mode: .isolate,
                depth: 1.0,
                monoMonitor: true,
                bypass: true
            )
        )
        let pipeline = try StereoSTFTPipeline(spectralProcessor: processor)
        let (outL, outR) = runPipeline(pipeline, left: inLeft, right: inRight, blockSize: 512)

        let compared = totalFrames - pipeline.latencySamples
        #expect(
            maxAbsoluteError(expected: inLeft, actual: outL, delay: pipeline.latencySamples, count: compared) < 1e-5)
        #expect(
            maxAbsoluteError(expected: inRight, actual: outR, delay: pipeline.latencySamples, count: compared) < 1e-5)
    }

    @Test("Live parameter smoothing transitions cleanly without glitches and converges to new targets")
    func liveParameterSmoothingPreventsClicksAndConverges() throws {
        let totalFrames = 40_960
        let (inLeft, inRight) = synthesizeStereoScene(tones: Self.fivePositionTones, frameCount: totalFrames)
        let hardLeftTone = Self.fivePositionTones[0]
        let hardRightTone = Self.fivePositionTones[4]

        let processor = SpatialIsolationProcessor(
            parameters: SpatialParameters(pan: -1.0, width: 0.30, mode: .isolate, depth: 1.0),
            smoothingFactor: 0.25
        )
        let pipeline = try StereoSTFTPipeline(spectralProcessor: processor)

        var outLeft = [Float](repeating: 0, count: totalFrames)
        var outRight = [Float](repeating: 0, count: totalFrames)

        let switchFrame = 16_384
        var offset = 0
        let blockSize = 512
        while offset < totalFrames {
            if offset == switchFrame {
                // Abruptly switch target from hard-left isolate to hard-right isolate mid-stream.
                processor.updateParameters { params in
                    params.pan = 1.0
                }
            }
            let chunk = min(blockSize, totalFrames - offset)
            inLeft.withUnsafeBufferPointer { inLPtr in
                inRight.withUnsafeBufferPointer { inRPtr in
                    outLeft.withUnsafeMutableBufferPointer { outLPtr in
                        outRight.withUnsafeMutableBufferPointer { outRPtr in
                            guard let inL = inLPtr.baseAddress,
                                let inR = inRPtr.baseAddress,
                                let outL = outLPtr.baseAddress,
                                let outR = outRPtr.baseAddress
                            else {
                                return
                            }
                            pipeline.process(
                                inputLeft: inL.advanced(by: offset),
                                inputRight: inR.advanced(by: offset),
                                outputLeft: outL.advanced(by: offset),
                                outputRight: outR.advanced(by: offset),
                                frameCount: chunk
                            )
                        }
                    }
                }
            }
            offset += chunk
        }

        // All output samples must be finite and within bounded amplitude.
        for index in 0..<totalFrames {
            #expect(outLeft[index].isFinite)
            #expect(outRight[index].isFinite)
            #expect(abs(outLeft[index]) <= 2.0)
            #expect(abs(outRight[index]) <= 2.0)
        }

        // Before the switch (steady state), hard-left dominates and hard-right is suppressed.
        let beforeRange = 4_096..<14_336
        let beforeLeftPower = stereoTonePower(
            left: outLeft,
            right: outRight,
            frequencyHz: hardLeftTone.frequencyHz,
            range: beforeRange
        )
        let beforeRightPower = stereoTonePower(
            left: outLeft,
            right: outRight,
            frequencyHz: hardRightTone.frequencyHz,
            range: beforeRange
        )
        #expect(powerRatioDB(beforeLeftPower, reference: beforeRightPower) > 35.0)

        // After the switch settles, hard-right dominates and hard-left is suppressed.
        let afterRange = 30_720..<(totalFrames - 2_048)
        let afterLeftPower = stereoTonePower(
            left: outLeft,
            right: outRight,
            frequencyHz: hardLeftTone.frequencyHz,
            range: afterRange
        )
        let afterRightPower = stereoTonePower(
            left: outLeft,
            right: outRight,
            frequencyHz: hardRightTone.frequencyHz,
            range: afterRange
        )
        #expect(powerRatioDB(afterRightPower, reference: afterLeftPower) > 35.0)

        // Compare step-change envelope smoothness on a continuous 440 Hz center tone when toggling cut -> bypass.
        let toneFrames = 24_576
        let centerSignal = (0..<toneFrames).map { index in
            Float(0.7 * sin(2.0 * Double.pi * 440.0 * Double(index) / Self.sampleRate))
        }
        let smoothedJump = try measureTransitionMaxStepDelta(
            signal: centerSignal,
            smoothingFactor: 0.20,
            switchFrame: 10_240
        )
        let instantJump = try measureTransitionMaxStepDelta(
            signal: centerSignal,
            smoothingFactor: 1.0,
            switchFrame: 10_240
        )
        #expect(smoothedJump < instantJump)
    }

    @Test("Handles silent input cleanly and reproduces identical output after reset")
    func silentInputAndResetReproducibility() throws {
        let totalFrames = 8_192
        let silence = [Float](repeating: 0, count: totalFrames)

        let processor = SpatialIsolationProcessor(
            parameters: SpatialParameters(pan: 0.0, width: 0.35, mode: .isolate, depth: 1.0)
        )
        let pipeline = try StereoSTFTPipeline(spectralProcessor: processor)
        let (silentL, silentR) = runPipeline(pipeline, left: silence, right: silence, blockSize: 512)
        for index in 0..<totalFrames {
            #expect(silentL[index] == 0.0)
            #expect(silentR[index] == 0.0)
        }

        // Mutate parameters, reset pipeline, and confirm two runs produce identical output.
        let (inL, inR) = synthesizeStereoScene(tones: Self.fivePositionTones, frameCount: totalFrames)
        processor.updateParameters(SpatialParameters(pan: 0.5, width: 0.30, mode: .cut, depth: 0.8))
        pipeline.reset()
        let (run1L, run1R) = runPipeline(pipeline, left: inL, right: inR, blockSize: 512)
        pipeline.reset()
        let (run2L, run2R) = runPipeline(pipeline, left: inL, right: inR, blockSize: 512)

        #expect(run1L == run2L)
        #expect(run1R == run2R)
    }

    @Test("4th-order Butterworth HPF and LPF magnitude responses match 24 dB/oct characteristics")
    func butterworthMagnitudeResponseCharacteristics() {
        let cutoff: Float = 1_000.0

        // Cutoff frequency yields -3.0103 dB (1 / sqrt(2)).
        let hpfAtCutoff = SpatialIsolationProcessor.highPassGain(at: cutoff, cutoffHz: cutoff)
        let lpfAtCutoff = SpatialIsolationProcessor.lowPassGain(at: cutoff, cutoffHz: cutoff)
        #expect(abs(Double(hpfAtCutoff) - (1.0 / sqrt(2.0))) < 1e-5)
        #expect(abs(Double(lpfAtCutoff) - (1.0 / sqrt(2.0))) < 1e-5)

        // 1 octave away: 1 / sqrt(1 + 2^8) = 1 / sqrt(257) ≈ -24.099 dB; passband side ≈ -0.017 dB.
        let expectedOneOctStopDB = -10.0 * log10(257.0)
        let expectedOneOctPassDB = -10.0 * log10(1.0 + 1.0 / 256.0)
        let hpfOneOctBelowDB = 20.0 * log10(Double(SpatialIsolationProcessor.highPassGain(at: 500.0, cutoffHz: cutoff)))
        let hpfOneOctAboveDB =
            20.0
            * log10(
                Double(SpatialIsolationProcessor.highPassGain(at: 2_000.0, cutoffHz: cutoff))
            )
        let lpfOneOctAboveDB =
            20.0
            * log10(
                Double(SpatialIsolationProcessor.lowPassGain(at: 2_000.0, cutoffHz: cutoff))
            )
        let lpfOneOctBelowDB = 20.0 * log10(Double(SpatialIsolationProcessor.lowPassGain(at: 500.0, cutoffHz: cutoff)))

        #expect(abs(hpfOneOctBelowDB - expectedOneOctStopDB) < 0.05)
        #expect(abs(hpfOneOctAboveDB - expectedOneOctPassDB) < 0.01)
        #expect(abs(lpfOneOctAboveDB - expectedOneOctStopDB) < 0.05)
        #expect(abs(lpfOneOctBelowDB - expectedOneOctPassDB) < 0.01)

        // 2 octaves into stopband: 1 / sqrt(1 + 4^8) ≈ -48.165 dB.
        let expectedTwoOctStopDB = -10.0 * log10(1.0 + pow(4.0, 8.0))
        let hpfTwoOctBelowDB = 20.0 * log10(Double(SpatialIsolationProcessor.highPassGain(at: 250.0, cutoffHz: cutoff)))
        let lpfTwoOctAboveDB =
            20.0
            * log10(
                Double(SpatialIsolationProcessor.lowPassGain(at: 4_000.0, cutoffHz: cutoff))
            )
        #expect(abs(hpfTwoOctBelowDB - expectedTwoOctStopDB) < 0.05)
        #expect(abs(lpfTwoOctAboveDB - expectedTwoOctStopDB) < 0.05)

        // Boundary / DC / non-finite guards and monotonicity.
        #expect(SpatialIsolationProcessor.highPassGain(at: 0.0, cutoffHz: cutoff) == 0.0)
        #expect(SpatialIsolationProcessor.lowPassGain(at: 0.0, cutoffHz: cutoff) == 1.0)
        #expect(SpatialIsolationProcessor.highPassGain(at: .nan, cutoffHz: cutoff) == 0.0)
        #expect(SpatialIsolationProcessor.lowPassGain(at: 500.0, cutoffHz: 0.0) == 0.0)
        #expect(
            SpatialIsolationProcessor.highPassGain(at: 200.0, cutoffHz: cutoff)
                < SpatialIsolationProcessor.highPassGain(at: 500.0, cutoffHz: cutoff))
        #expect(
            SpatialIsolationProcessor.lowPassGain(at: 200.0, cutoffHz: cutoff)
                > SpatialIsolationProcessor.lowPassGain(at: 500.0, cutoffHz: cutoff))

        let disabledParams = SpatialParameters(
            hpfEnabled: false, hpfFrequencyHz: 500.0, lpfEnabled: false, lpfFrequencyHz: 2_000.0)
        #expect(SpatialIsolationProcessor.bandMaskGain(at: 50.0, parameters: disabledParams) == 1.0)
        #expect(SpatialIsolationProcessor.bandMaskGain(at: 15_000.0, parameters: disabledParams) == 1.0)
    }

    @Test("HPF, LPF, and bandpass configurations attenuate stopband tones while preserving passband")
    func hpfLpfAndBandpassAttenuation() throws {
        let totalFrames = 24_576
        let steadyRange = 4_096..<(totalFrames - 2_048)
        let tones: [PannedTone] = [
            PannedTone(label: "sub", pan: 0.0, frequencyHz: 100.0, amplitude: 0.25),
            PannedTone(label: "mid", pan: 0.0, frequencyHz: 1_500.0, amplitude: 0.25),
            PannedTone(label: "air", pan: 0.0, frequencyHz: 12_000.0, amplitude: 0.25),
        ]
        let (inLeft, inRight) = synthesizeStereoScene(tones: tones, frameCount: totalFrames)
        let basePowers = tones.map {
            stereoTonePower(left: inLeft, right: inRight, frequencyHz: $0.frequencyHz, range: steadyRange)
        }

        // HPF at 500 Hz attenuates 100 Hz while passing 1.5 kHz and 12 kHz.
        let hpfProcessor = SpatialIsolationProcessor(
            parameters: SpatialParameters(
                pan: 0.0,
                width: 0.35,
                mode: .isolate,
                depth: 1.0,
                hpfEnabled: true,
                hpfFrequencyHz: 500.0
            )
        )
        let hpfPipeline = try StereoSTFTPipeline(spectralProcessor: hpfProcessor)
        let (hpfL, hpfR) = runPipeline(hpfPipeline, left: inLeft, right: inRight, blockSize: 512)
        #expect(
            powerRatioDB(
                stereoTonePower(left: hpfL, right: hpfR, frequencyHz: 100.0, range: steadyRange),
                reference: basePowers[0]
            ) < -45.0
        )
        #expect(
            abs(
                powerRatioDB(
                    stereoTonePower(left: hpfL, right: hpfR, frequencyHz: 1_500.0, range: steadyRange),
                    reference: basePowers[1]
                )
            ) < 0.5
        )
        #expect(
            abs(
                powerRatioDB(
                    stereoTonePower(left: hpfL, right: hpfR, frequencyHz: 12_000.0, range: steadyRange),
                    reference: basePowers[2]
                )
            ) < 0.5
        )

        // LPF at 4 kHz attenuates 12 kHz while passing 100 Hz and 1.5 kHz.
        let lpfProcessor = SpatialIsolationProcessor(
            parameters: SpatialParameters(
                pan: 0.0,
                width: 0.35,
                mode: .isolate,
                depth: 1.0,
                lpfEnabled: true,
                lpfFrequencyHz: 4_000.0
            )
        )
        let lpfPipeline = try StereoSTFTPipeline(spectralProcessor: lpfProcessor)
        let (lpfL, lpfR) = runPipeline(lpfPipeline, left: inLeft, right: inRight, blockSize: 512)
        #expect(
            abs(
                powerRatioDB(
                    stereoTonePower(left: lpfL, right: lpfR, frequencyHz: 100.0, range: steadyRange),
                    reference: basePowers[0]
                )
            ) < 0.5
        )
        #expect(
            abs(
                powerRatioDB(
                    stereoTonePower(left: lpfL, right: lpfR, frequencyHz: 1_500.0, range: steadyRange),
                    reference: basePowers[1]
                )
            ) < 0.5
        )
        #expect(
            powerRatioDB(
                stereoTonePower(left: lpfL, right: lpfR, frequencyHz: 12_000.0, range: steadyRange),
                reference: basePowers[2]
            ) < -35.0
        )

        // Combined HPF (500 Hz) + LPF (4 kHz) passes only 1.5 kHz and rejects both 100 Hz and 12 kHz.
        let bpProcessor = SpatialIsolationProcessor(
            parameters: SpatialParameters(
                pan: 0.0,
                width: 0.35,
                mode: .isolate,
                depth: 1.0,
                hpfEnabled: true,
                hpfFrequencyHz: 500.0,
                lpfEnabled: true,
                lpfFrequencyHz: 4_000.0
            )
        )
        let bpPipeline = try StereoSTFTPipeline(spectralProcessor: bpProcessor)
        let (bpL, bpR) = runPipeline(bpPipeline, left: inLeft, right: inRight, blockSize: 512)
        #expect(
            powerRatioDB(
                stereoTonePower(left: bpL, right: bpR, frequencyHz: 100.0, range: steadyRange),
                reference: basePowers[0]
            ) < -45.0
        )
        #expect(
            abs(
                powerRatioDB(
                    stereoTonePower(left: bpL, right: bpR, frequencyHz: 1_500.0, range: steadyRange),
                    reference: basePowers[1]
                )
            ) < 0.5
        )
        #expect(
            powerRatioDB(
                stereoTonePower(left: bpL, right: bpR, frequencyHz: 12_000.0, range: steadyRange),
                reference: basePowers[2]
            ) < -35.0
        )
    }

    @Test("Combines HPF/LPF band mask cleanly with isolate and cut modes on multi-pan multi-band scenes")
    func combinedSpatialAndBandMaskInIsolateAndCutModes() throws {
        let totalFrames = 24_576
        let steadyRange = 4_096..<(totalFrames - 2_048)
        let tones: [PannedTone] = [
            PannedTone(label: "center-low", pan: 0.0, frequencyHz: 80.0, amplitude: 0.2),
            PannedTone(label: "center-mid", pan: 0.0, frequencyHz: 1_000.0, amplitude: 0.2),
            PannedTone(label: "center-high", pan: 0.0, frequencyHz: 10_000.0, amplitude: 0.2),
            PannedTone(label: "left-mid", pan: -0.8, frequencyHz: 1_200.0, amplitude: 0.2),
        ]
        let (inLeft, inRight) = synthesizeStereoScene(tones: tones, frameCount: totalFrames)
        let basePowers = tones.map {
            stereoTonePower(left: inLeft, right: inRight, frequencyHz: $0.frequencyHz, range: steadyRange)
        }

        // Isolate center midband (HPF 300 Hz, LPF 3.5 kHz): retains only center 1 kHz.
        let isoProcessor = SpatialIsolationProcessor(
            parameters: SpatialParameters(
                pan: 0.0,
                width: 0.35,
                mode: .isolate,
                depth: 1.0,
                hpfEnabled: true,
                hpfFrequencyHz: 300.0,
                lpfEnabled: true,
                lpfFrequencyHz: 3_500.0
            )
        )
        let isoPipeline = try StereoSTFTPipeline(spectralProcessor: isoProcessor)
        let (isoL, isoR) = runPipeline(isoPipeline, left: inLeft, right: inRight, blockSize: 512)

        #expect(
            powerRatioDB(
                stereoTonePower(left: isoL, right: isoR, frequencyHz: 80.0, range: steadyRange),
                reference: basePowers[0]
            ) < -40.0
        )
        #expect(
            abs(
                powerRatioDB(
                    stereoTonePower(left: isoL, right: isoR, frequencyHz: 1_000.0, range: steadyRange),
                    reference: basePowers[1]
                )
            ) < 0.5
        )
        #expect(
            powerRatioDB(
                stereoTonePower(left: isoL, right: isoR, frequencyHz: 10_000.0, range: steadyRange),
                reference: basePowers[2]
            ) < -35.0
        )
        #expect(
            powerRatioDB(
                stereoTonePower(left: isoL, right: isoR, frequencyHz: 1_200.0, range: steadyRange),
                reference: basePowers[3]
            ) < -30.0
        )

        // Cut center midband (HPF 300 Hz, LPF 3.5 kHz): removes center 1 kHz while keeping center 80 Hz,
        // center 10 kHz, and left 1.2 kHz untouched.
        let cutProcessor = SpatialIsolationProcessor(
            parameters: SpatialParameters(
                pan: 0.0,
                width: 0.35,
                mode: .cut,
                depth: 1.0,
                hpfEnabled: true,
                hpfFrequencyHz: 300.0,
                lpfEnabled: true,
                lpfFrequencyHz: 3_500.0
            )
        )
        let cutPipeline = try StereoSTFTPipeline(spectralProcessor: cutProcessor)
        let (cutL, cutR) = runPipeline(cutPipeline, left: inLeft, right: inRight, blockSize: 512)

        #expect(
            abs(
                powerRatioDB(
                    stereoTonePower(left: cutL, right: cutR, frequencyHz: 80.0, range: steadyRange),
                    reference: basePowers[0]
                )
            ) < 0.5
        )
        #expect(
            powerRatioDB(
                stereoTonePower(left: cutL, right: cutR, frequencyHz: 1_000.0, range: steadyRange),
                reference: basePowers[1]
            ) < -30.0
        )
        #expect(
            abs(
                powerRatioDB(
                    stereoTonePower(left: cutL, right: cutR, frequencyHz: 10_000.0, range: steadyRange),
                    reference: basePowers[2]
                )
            ) < 0.5
        )
        #expect(
            abs(
                powerRatioDB(
                    stereoTonePower(left: cutL, right: cutR, frequencyHz: 1_200.0, range: steadyRange),
                    reference: basePowers[3]
                )
            ) < 0.5
        )
    }

    @Test("HPF and LPF respect depth scaling and bypass passthrough")
    func bandFilterRespectsDepthAndBypass() throws {
        let totalFrames = 16_384
        let steadyRange = 4_096..<(totalFrames - 2_048)
        let tones: [PannedTone] = [
            PannedTone(label: "center-low", pan: 0.0, frequencyHz: 100.0, amplitude: 0.25),
            PannedTone(label: "center-mid", pan: 0.0, frequencyHz: 1_000.0, amplitude: 0.25),
        ]
        let (inLeft, inRight) = synthesizeStereoScene(tones: tones, frameCount: totalFrames)
        let baseLow = stereoTonePower(left: inLeft, right: inRight, frequencyHz: 100.0, range: steadyRange)

        // Depth == 0.0 gives exact reconstruction even when HPF/LPF are enabled.
        let dryProcessor = SpatialIsolationProcessor(
            parameters: SpatialParameters(
                pan: 0.0,
                width: 0.35,
                mode: .isolate,
                depth: 0.0,
                hpfEnabled: true,
                hpfFrequencyHz: 600.0,
                lpfEnabled: true,
                lpfFrequencyHz: 2_000.0
            )
        )
        let dryPipeline = try StereoSTFTPipeline(spectralProcessor: dryProcessor)
        let (dryL, dryR) = runPipeline(dryPipeline, left: inLeft, right: inRight, blockSize: 512)
        let compared = totalFrames - dryPipeline.latencySamples
        #expect(
            maxAbsoluteError(expected: inLeft, actual: dryL, delay: dryPipeline.latencySamples, count: compared) < 1e-5
        )
        #expect(
            maxAbsoluteError(expected: inRight, actual: dryR, delay: dryPipeline.latencySamples, count: compared)
                < 1e-5
        )

        // Depth == 0.5 attenuates stopband to ~-6.02 dB.
        let halfProcessor = SpatialIsolationProcessor(
            parameters: SpatialParameters(
                pan: 0.0,
                width: 0.35,
                mode: .isolate,
                depth: 0.5,
                hpfEnabled: true,
                hpfFrequencyHz: 600.0
            )
        )
        let halfPipeline = try StereoSTFTPipeline(spectralProcessor: halfProcessor)
        let (halfL, halfR) = runPipeline(halfPipeline, left: inLeft, right: inRight, blockSize: 512)
        let halfLowDB = powerRatioDB(
            stereoTonePower(left: halfL, right: halfR, frequencyHz: 100.0, range: steadyRange),
            reference: baseLow
        )
        #expect(abs(halfLowDB - (-6.02)) < 0.5)

        // Bypass == true ignores HPF/LPF and yields exact reconstruction.
        let bypassProcessor = SpatialIsolationProcessor(
            parameters: SpatialParameters(
                pan: 0.0,
                width: 0.35,
                mode: .isolate,
                depth: 1.0,
                bypass: true,
                hpfEnabled: true,
                hpfFrequencyHz: 600.0,
                lpfEnabled: true,
                lpfFrequencyHz: 2_000.0
            )
        )
        let bypassPipeline = try StereoSTFTPipeline(spectralProcessor: bypassProcessor)
        let (bypL, bypR) = runPipeline(bypassPipeline, left: inLeft, right: inRight, blockSize: 512)
        #expect(
            maxAbsoluteError(expected: inLeft, actual: bypL, delay: bypassPipeline.latencySamples, count: compared)
                < 1e-5
        )
        #expect(
            maxAbsoluteError(expected: inRight, actual: bypR, delay: bypassPipeline.latencySamples, count: compared)
                < 1e-5
        )
    }

    @Test("Cutoff frequencies scale accurately across 44.1 kHz and 96 kHz sample rates")
    func cutoffAccuracyAcrossSampleRates() throws {
        for sampleRate in [44_100.0, 96_000.0] {
            let totalFrames = 32_768
            let steadyRange = 8_192..<(totalFrames - 4_096)
            let cutoffHz: Float = 2_000.0
            let tones: [PannedTone] = [
                PannedTone(label: "below", pan: 0.0, frequencyHz: 500.0, amplitude: 0.25),
                PannedTone(label: "at-cutoff", pan: 0.0, frequencyHz: Double(cutoffHz), amplitude: 0.25),
                PannedTone(label: "above", pan: 0.0, frequencyHz: 8_000.0, amplitude: 0.25),
            ]
            let (inLeft, inRight) = synthesizeStereoScene(
                tones: tones,
                frameCount: totalFrames,
                sampleRate: sampleRate
            )
            let baseBelow = stereoTonePower(
                left: inLeft,
                right: inRight,
                frequencyHz: 500.0,
                range: steadyRange,
                sampleRate: sampleRate
            )
            let baseCutoff = stereoTonePower(
                left: inLeft,
                right: inRight,
                frequencyHz: Double(cutoffHz),
                range: steadyRange,
                sampleRate: sampleRate
            )
            let baseAbove = stereoTonePower(
                left: inLeft,
                right: inRight,
                frequencyHz: 8_000.0,
                range: steadyRange,
                sampleRate: sampleRate
            )

            let processor = SpatialIsolationProcessor(
                parameters: SpatialParameters(
                    pan: 0.0,
                    width: 0.35,
                    mode: .isolate,
                    depth: 1.0,
                    lpfEnabled: true,
                    lpfFrequencyHz: cutoffHz
                )
            )
            let pipeline = try StereoSTFTPipeline(sampleRate: sampleRate, spectralProcessor: processor)
            let (outL, outR) = runPipeline(pipeline, left: inLeft, right: inRight, blockSize: 512)

            let belowDB = powerRatioDB(
                stereoTonePower(
                    left: outL, right: outR, frequencyHz: 500.0, range: steadyRange, sampleRate: sampleRate),
                reference: baseBelow
            )
            let cutoffDB = powerRatioDB(
                stereoTonePower(
                    left: outL,
                    right: outR,
                    frequencyHz: Double(cutoffHz),
                    range: steadyRange,
                    sampleRate: sampleRate
                ),
                reference: baseCutoff
            )
            let aboveDB = powerRatioDB(
                stereoTonePower(
                    left: outL,
                    right: outR,
                    frequencyHz: 8_000.0,
                    range: steadyRange,
                    sampleRate: sampleRate
                ),
                reference: baseAbove
            )

            #expect(abs(belowDB) < 0.5)
            #expect(abs(cutoffDB - (-3.01)) < 0.75)
            #expect(aboveDB < -45.0)
        }
    }

    @Test("Live HPF/LPF toggle and cutoff sweeps smooth transitions without clicks and converge")
    func liveBandFilterSmoothingAndConvergence() throws {
        let totalFrames = 65_536
        let tones: [PannedTone] = [
            PannedTone(label: "low", pan: 0.0, frequencyHz: 120.0, amplitude: 0.3),
            PannedTone(label: "high", pan: 0.0, frequencyHz: 2_400.0, amplitude: 0.3),
        ]
        let (inLeft, inRight) = synthesizeStereoScene(tones: tones, frameCount: totalFrames)
        let baseLow = stereoTonePower(left: inLeft, right: inRight, frequencyHz: 120.0, range: 4_096..<14_336)

        let processor = SpatialIsolationProcessor(
            parameters: SpatialParameters(
                pan: 0.0,
                width: 0.35,
                mode: .isolate,
                depth: 1.0,
                hpfEnabled: false,
                hpfFrequencyHz: 80.0
            ),
            smoothingFactor: 0.25
        )
        let pipeline = try StereoSTFTPipeline(spectralProcessor: processor)

        var outLeft = [Float](repeating: 0, count: totalFrames)
        var outRight = [Float](repeating: 0, count: totalFrames)
        var offset = 0
        let blockSize = 512

        while offset < totalFrames {
            if offset == 16_384 {
                processor.updateParameters { params in
                    params.hpfEnabled = true
                    params.hpfFrequencyHz = 600.0
                }
            } else if offset == 40_960 {
                processor.updateParameters { params in
                    params.hpfFrequencyHz = 3_500.0
                }
            }
            let chunk = min(blockSize, totalFrames - offset)
            inLeft.withUnsafeBufferPointer { inLPtr in
                inRight.withUnsafeBufferPointer { inRPtr in
                    outLeft.withUnsafeMutableBufferPointer { outLPtr in
                        outRight.withUnsafeMutableBufferPointer { outRPtr in
                            guard let inL = inLPtr.baseAddress,
                                let inR = inRPtr.baseAddress,
                                let outL = outLPtr.baseAddress,
                                let outR = outRPtr.baseAddress
                            else {
                                return
                            }
                            pipeline.process(
                                inputLeft: inL.advanced(by: offset),
                                inputRight: inR.advanced(by: offset),
                                outputLeft: outL.advanced(by: offset),
                                outputRight: outR.advanced(by: offset),
                                frameCount: chunk
                            )
                        }
                    }
                }
            }
            offset += chunk
        }

        for index in 0..<totalFrames {
            #expect(outLeft[index].isFinite)
            #expect(outRight[index].isFinite)
            #expect(abs(outLeft[index]) <= 2.0)
            #expect(abs(outRight[index]) <= 2.0)
        }

        // Phase 1 (HPF off): both 120 Hz and 2.4 kHz pass.
        let p1LowDB = powerRatioDB(
            stereoTonePower(left: outLeft, right: outRight, frequencyHz: 120.0, range: 4_096..<14_336),
            reference: baseLow
        )
        #expect(abs(p1LowDB) < 0.5)

        // Phase 2 (HPF 600 Hz, settled): 120 Hz is attenuated while 2.4 kHz passes.
        let phase2Range = 32_768..<38_912
        let baseLowP2 = stereoTonePower(left: inLeft, right: inRight, frequencyHz: 120.0, range: phase2Range)
        let baseHighP2 = stereoTonePower(left: inLeft, right: inRight, frequencyHz: 2_400.0, range: phase2Range)
        let p2LowDB = powerRatioDB(
            stereoTonePower(left: outLeft, right: outRight, frequencyHz: 120.0, range: phase2Range),
            reference: baseLowP2
        )
        let p2HighDB = powerRatioDB(
            stereoTonePower(left: outLeft, right: outRight, frequencyHz: 2_400.0, range: phase2Range),
            reference: baseHighP2
        )
        #expect(p2LowDB < -45.0)
        #expect(abs(p2HighDB) < 0.5)

        // Phase 3 (HPF swept to 3.5 kHz, settled): 2.4 kHz becomes attenuated as well.
        let phase3Range = 55_296..<(totalFrames - 2_048)
        let baseHighP3 = stereoTonePower(
            left: inLeft,
            right: inRight,
            frequencyHz: 2_400.0,
            range: phase3Range
        )
        let p3HighDB = powerRatioDB(
            stereoTonePower(
                left: outLeft,
                right: outRight,
                frequencyHz: 2_400.0,
                range: phase3Range
            ),
            reference: baseHighP3
        )
        #expect(p3HighDB < -10.0)

        // Compare step-change envelope jump on continuous 120 Hz tone when enabling HPF 600 Hz.
        let lowSignal = (0..<24_576).map { index in
            Float(0.7 * sin(2.0 * Double.pi * 120.0 * Double(index) / Self.sampleRate))
        }
        let smoothedJump = try measureHPFToggleMaxStepDelta(
            signal: lowSignal,
            smoothingFactor: 0.20,
            switchFrame: 10_240
        )
        let instantJump = try measureHPFToggleMaxStepDelta(
            signal: lowSignal,
            smoothingFactor: 1.0,
            switchFrame: 10_240
        )
        #expect(smoothedJump < instantJump)
    }

    @Test("Smooth 4th-order Butterworth roll-off substantially reduces time-domain ringing vs brick-wall cut")
    func butterworthReducesRingingComparedToBrickWall() throws {
        let totalFrames = 16_384
        let impulseIndex = 8_192
        var impulse = [Float](repeating: 0, count: totalFrames)
        impulse[impulseIndex] = 1.0

        // Measure smooth Butterworth LPF at 1 kHz.
        let smoothProcessor = SpatialIsolationProcessor(
            parameters: SpatialParameters(
                pan: 0.0,
                width: 0.35,
                mode: .isolate,
                depth: 1.0,
                lpfEnabled: true,
                lpfFrequencyHz: 1_000.0
            )
        )
        let smoothPipeline = try StereoSTFTPipeline(spectralProcessor: smoothProcessor)
        let (smoothOutL, _) = runPipeline(smoothPipeline, left: impulse, right: impulse, blockSize: 512)

        // Measure brick-wall LPF at 1 kHz for comparison.
        let brickPipeline = try StereoSTFTPipeline()
        var brickOutL = [Float](repeating: 0, count: totalFrames)
        var brickOutR = [Float](repeating: 0, count: totalFrames)
        let binStep = brickPipeline.sampleRate / Double(brickPipeline.configuration.fftSize)
        impulse.withUnsafeBufferPointer { inPtr in
            brickOutL.withUnsafeMutableBufferPointer { outLPtr in
                brickOutR.withUnsafeMutableBufferPointer { outRPtr in
                    guard let inBase = inPtr.baseAddress,
                        let outLBase = outLPtr.baseAddress,
                        let outRBase = outRPtr.baseAddress
                    else {
                        return
                    }
                    brickPipeline.process(
                        inputLeft: inBase,
                        inputRight: inBase,
                        outputLeft: outLBase,
                        outputRight: outRBase,
                        frameCount: totalFrames
                    ) { spectrum in
                        for bin in 0..<spectrum.binCount {
                            if Double(bin) * binStep > 1_000.0 {
                                spectrum.leftReal[bin] = 0
                                spectrum.leftImag[bin] = 0
                                spectrum.rightReal[bin] = 0
                                spectrum.rightImag[bin] = 0
                            }
                        }
                    }
                }
            }
        }

        let expectedCenter = impulseIndex + smoothPipeline.latencySamples
        let ringStart = expectedCenter - 768
        let ringEnd = expectedCenter + 768
        let exclusionHalfWidth = 160

        var smoothRingingEnergy = 0.0
        var brickRingingEnergy = 0.0
        for index in ringStart..<ringEnd where abs(index - expectedCenter) >= exclusionHalfWidth {
            let sVal = Double(smoothOutL[index])
            let bVal = Double(brickOutL[index])
            smoothRingingEnergy += sVal * sVal
            brickRingingEnergy += bVal * bVal
        }

        #expect(brickRingingEnergy > 0.0)
        #expect(smoothRingingEnergy < brickRingingEnergy * 0.2)
    }

    // MARK: - Signal Synthesis & Analysis Helpers

    private func synthesizeStereoScene(
        tones: [PannedTone],
        frameCount: Int,
        sampleRate: Double = SpatialIsolationProcessorTests.sampleRate
    ) -> (left: [Float], right: [Float]) {
        var left = [Float](repeating: 0, count: frameCount)
        var right = [Float](repeating: 0, count: frameCount)

        for tone in tones {
            let theta = Double(tone.pan + 1.0) * (Double.pi * 0.25)
            let leftGain = Double(tone.amplitude) * cos(theta)
            let rightGain = Double(tone.amplitude) * sin(theta)
            let omega = 2.0 * Double.pi * tone.frequencyHz / sampleRate

            for index in 0..<frameCount {
                let sample = sin(omega * Double(index))
                left[index] += Float(leftGain * sample)
                right[index] += Float(rightGain * sample)
            }
        }

        return (left, right)
    }

    private func runPipeline(
        _ pipeline: StereoSTFTPipeline,
        left: [Float],
        right: [Float],
        blockSize: Int
    ) -> (left: [Float], right: [Float]) {
        let totalFrames = min(left.count, right.count)
        var outLeft = [Float](repeating: 0, count: totalFrames)
        var outRight = [Float](repeating: 0, count: totalFrames)

        var offset = 0
        while offset < totalFrames {
            let chunk = min(blockSize, totalFrames - offset)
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
                            pipeline.process(
                                inputLeft: inL.advanced(by: offset),
                                inputRight: inR.advanced(by: offset),
                                outputLeft: outL.advanced(by: offset),
                                outputRight: outR.advanced(by: offset),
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

    /// Computes Hann-windowed single-frequency DFT power in one channel over `range`.
    private func monoTonePower(
        samples: [Float],
        frequencyHz: Double,
        range: Range<Int>,
        sampleRate: Double = SpatialIsolationProcessorTests.sampleRate
    ) -> Double {
        let count = range.count
        guard count > 0 else {
            return 0.0
        }
        let omega = 2.0 * Double.pi * frequencyHz / sampleRate
        let twoPiOverN = 2.0 * Double.pi / Double(count)

        var realSum = 0.0
        var imagSum = 0.0
        var windowSum = 0.0

        for offset in 0..<count {
            let window = 0.5 * (1.0 - cos(twoPiOverN * Double(offset)))
            let sample = Double(samples[range.lowerBound + offset]) * window
            let phase = omega * Double(offset)
            realSum += sample * cos(phase)
            imagSum -= sample * sin(phase)
            windowSum += window
        }

        guard windowSum > 0 else {
            return 0.0
        }
        let scale = 2.0 / windowSum
        let real = realSum * scale
        let imag = imagSum * scale
        return real * real + imag * imag
    }

    private func stereoTonePower(
        left: [Float],
        right: [Float],
        frequencyHz: Double,
        range: Range<Int>,
        sampleRate: Double = SpatialIsolationProcessorTests.sampleRate
    ) -> Double {
        monoTonePower(samples: left, frequencyHz: frequencyHz, range: range, sampleRate: sampleRate)
            + monoTonePower(samples: right, frequencyHz: frequencyHz, range: range, sampleRate: sampleRate)
    }

    private func powerRatioDB(_ power: Double, reference: Double) -> Double {
        let safePower = max(power, 1e-20)
        let safeRef = max(reference, 1e-20)
        return 10.0 * log10(safePower / safeRef)
    }

    private func maxAbsoluteError(
        expected: [Float],
        actual: [Float],
        delay: Int,
        count: Int
    ) -> Float {
        var maxErr: Float = 0
        for index in 0..<count {
            let err = abs(expected[index] - actual[index + delay])
            if err > maxErr {
                maxErr = err
            }
        }
        return maxErr
    }

    /// Measures the peak hop-to-hop RMS envelope jump across an abrupt `cut -> bypass` transition.
    private func measureTransitionMaxStepDelta(
        signal: [Float],
        smoothingFactor: Float,
        switchFrame: Int
    ) throws -> Double {
        let processor = SpatialIsolationProcessor(
            parameters: SpatialParameters(pan: 0.0, width: 0.35, mode: .cut, depth: 1.0, bypass: false),
            smoothingFactor: smoothingFactor
        )
        let pipeline = try StereoSTFTPipeline(spectralProcessor: processor)
        let totalFrames = signal.count
        var outL = [Float](repeating: 0, count: totalFrames)
        var outR = [Float](repeating: 0, count: totalFrames)

        var offset = 0
        let blockSize = 512
        while offset < totalFrames {
            if offset == switchFrame {
                processor.updateParameters { params in
                    params.bypass = true
                }
            }
            let chunk = min(blockSize, totalFrames - offset)
            signal.withUnsafeBufferPointer { inPtr in
                outL.withUnsafeMutableBufferPointer { outLPtr in
                    outR.withUnsafeMutableBufferPointer { outRPtr in
                        guard let inBase = inPtr.baseAddress,
                            let outLBase = outLPtr.baseAddress,
                            let outRBase = outRPtr.baseAddress
                        else {
                            return
                        }
                        pipeline.process(
                            inputLeft: inBase.advanced(by: offset),
                            inputRight: inBase.advanced(by: offset),
                            outputLeft: outLBase.advanced(by: offset),
                            outputRight: outRBase.advanced(by: offset),
                            frameCount: chunk
                        )
                    }
                }
            }
            offset += chunk
        }

        // Compute RMS per 512-sample hop across the transition window and find peak hop-to-hop delta.
        let windowStart = switchFrame
        let windowEnd = min(totalFrames - blockSize, switchFrame + 8_192)
        var previousRMS = 0.0
        var maxDelta = 0.0
        var pos = windowStart
        var isFirst = true
        while pos < windowEnd {
            var sumSq = 0.0
            for index in pos..<(pos + blockSize) {
                let value = Double(outL[index])
                sumSq += value * value
            }
            let rms = sqrt(sumSq / Double(blockSize))
            if !isFirst {
                maxDelta = max(maxDelta, abs(rms - previousRMS))
            }
            previousRMS = rms
            isFirst = false
            pos += blockSize
        }
        return maxDelta
    }

    /// Measures the peak hop-to-hop RMS envelope jump when toggling HPF on over a continuous tone.
    private func measureHPFToggleMaxStepDelta(
        signal: [Float],
        smoothingFactor: Float,
        switchFrame: Int
    ) throws -> Double {
        let processor = SpatialIsolationProcessor(
            parameters: SpatialParameters(
                pan: 0.0,
                width: 0.35,
                mode: .isolate,
                depth: 1.0,
                hpfEnabled: false,
                hpfFrequencyHz: 600.0
            ),
            smoothingFactor: smoothingFactor
        )
        let pipeline = try StereoSTFTPipeline(spectralProcessor: processor)
        let totalFrames = signal.count
        var outL = [Float](repeating: 0, count: totalFrames)
        var outR = [Float](repeating: 0, count: totalFrames)

        var offset = 0
        let blockSize = 512
        while offset < totalFrames {
            if offset == switchFrame {
                processor.updateParameters { params in
                    params.hpfEnabled = true
                }
            }
            let chunk = min(blockSize, totalFrames - offset)
            signal.withUnsafeBufferPointer { inPtr in
                outL.withUnsafeMutableBufferPointer { outLPtr in
                    outR.withUnsafeMutableBufferPointer { outRPtr in
                        guard let inBase = inPtr.baseAddress,
                            let outLBase = outLPtr.baseAddress,
                            let outRBase = outRPtr.baseAddress
                        else {
                            return
                        }
                        pipeline.process(
                            inputLeft: inBase.advanced(by: offset),
                            inputRight: inBase.advanced(by: offset),
                            outputLeft: outLBase.advanced(by: offset),
                            outputRight: outRBase.advanced(by: offset),
                            frameCount: chunk
                        )
                    }
                }
            }
            offset += chunk
        }

        let windowStart = switchFrame
        let windowEnd = min(totalFrames - blockSize, switchFrame + 8_192)
        var previousRMS = 0.0
        var maxDelta = 0.0
        var pos = windowStart
        var isFirst = true
        while pos < windowEnd {
            var sumSq = 0.0
            for index in pos..<(pos + blockSize) {
                let value = Double(outL[index])
                sumSq += value * value
            }
            let rms = sqrt(sumSq / Double(blockSize))
            if !isFirst {
                maxDelta = max(maxDelta, abs(rms - previousRMS))
            }
            previousRMS = rms
            isFirst = false
            pos += blockSize
        }
        return maxDelta
    }

    @Test("Spectrum analyzer integration preserves bit-exact audio output and captures pre-mask input")
    func spectrumAnalyzerIntegration() throws {
        let totalFrames = 10_240
        let centerTone = PannedTone(label: "center", pan: 0.0, frequencyHz: 1_000.0, amplitude: 0.45)
        let (inLeft, inRight) = synthesizeStereoScene(tones: [centerTone], frameCount: totalFrames)

        let config = SpatialSpectrumGridConfiguration()
        guard let targetBand = config.bandIndex(forFrequencyHz: 1_000.0) else {
            Issue.record("Expected valid band for 1_000 Hz")
            return
        }
        let centerCol = config.panColumns / 2

        let testParamsList: [SpatialParameters] = [
            SpatialParameters(pan: 1.0, width: 0.25, mode: .isolate, depth: 1.0, bypass: false),
            SpatialParameters(pan: 0.0, width: 0.35, mode: .cut, depth: 1.0, bypass: false),
            SpatialParameters(pan: 0.0, width: 0.35, mode: .isolate, depth: 0.0, bypass: false),
            SpatialParameters(pan: 0.0, width: 0.35, mode: .isolate, depth: 1.0, bypass: true),
        ]

        for params in testParamsList {
            let baselineProcessor = SpatialIsolationProcessor(parameters: params)
            let baselinePipeline = try StereoSTFTPipeline(
                sampleRate: Self.sampleRate,
                spectralProcessor: baselineProcessor
            )
            let baselineOut = runPipeline(baselinePipeline, left: inLeft, right: inRight, blockSize: 512)

            let spectrumBuffer = SpatialSpectrumBuffer(configuration: config)
            let analyzer = SpatialSpectrumAnalyzer(
                sampleRate: Self.sampleRate,
                buffer: spectrumBuffer,
                attackFactor: 1.0,
                releaseFactor: 1.0
            )
            let analyzerProcessor = SpatialIsolationProcessor(
                parameters: params,
                spectrumAnalyzer: analyzer
            )
            let analyzerPipeline = try StereoSTFTPipeline(
                sampleRate: Self.sampleRate,
                spectralProcessor: analyzerProcessor
            )
            let analyzerOut = runPipeline(analyzerPipeline, left: inLeft, right: inRight, blockSize: 512)

            #expect(baselineOut.left == analyzerOut.left)
            #expect(baselineOut.right == analyzerOut.right)

            let snapshot = spectrumBuffer.latestSnapshot()
            #expect(!snapshot.isSilent)
            #expect(snapshot.value(panIndex: centerCol, bandIndex: targetBand) > 0.5)

            // Resetting the pipeline/processor also clears the visualization snapshot to silence.
            analyzerPipeline.reset()
            let afterReset = spectrumBuffer.latestSnapshot()
            #expect(afterReset.isSilent)
        }
    }

    @Test("Double-tracked hard-L/R distorted guitars + center vocal isolate cleanly without musical noise")
    func doubleTrackedDistortedGuitarsWithCenterVocal() throws {
        let totalFrames = 96_000  // 2.0 seconds at 48 kHz
        let steadyRange = 12_288..<(totalFrames - 4_096)

        let guitarL = synthesizeDistortedGuitar(seed: 0x1111_2222_3333_4444, detuneRatio: 1.0, frameCount: totalFrames)
        let guitarR = synthesizeDistortedGuitar(
            seed: 0x9999_AAAA_BBBB_CCCC,
            detuneRatio: 1.0035,
            frameCount: totalFrames
        )
        let centerVocal = synthesizeCenterVocal(frameCount: totalFrames)

        // 0. Pure broadband uncorrelated hard-L/R signal: verify near-unity retention, high waveform correlation,
        //    deep R rejection, and low frame-to-frame gain jitter.
        let broadbandL = synthesizeBroadbandBandlimited(seed: 0x2468_1357_AAAA_0001, frameCount: totalFrames)
        let broadbandR = synthesizeBroadbandBandlimited(seed: 0x1357_2468_BBBB_0002, frameCount: totalFrames)
        let pureLeftProcessor = SpatialIsolationProcessor(
            parameters: SpatialParameters(pan: -1.0, width: 0.35, mode: .isolate, depth: 1.0)
        )
        let pureLeftPipeline = try StereoSTFTPipeline(spectralProcessor: pureLeftProcessor)
        let (pureIsoLL, pureIsoLR) = runPipeline(pureLeftPipeline, left: broadbandL, right: broadbandR, blockSize: 512)
        let delay = pureLeftPipeline.latencySamples

        let pureLeftRetention = projectedGainDB(
            output: pureIsoLL,
            reference: broadbandL,
            delay: delay,
            range: steadyRange
        )
        let pureLeftCorrelation = normalizedCorrelation(
            output: pureIsoLL,
            reference: broadbandL,
            delay: delay,
            range: steadyRange
        )
        let pureRightLeakDB = powerRatioDB(
            signalPower(pureIsoLR, range: (steadyRange.lowerBound + delay)..<(steadyRange.upperBound + delay)),
            reference: signalPower(broadbandR, range: steadyRange)
        )
        #expect(
            pureLeftRetention > -1.5,
            "Pure uncorrelated hard-L broadband signal should remain near unity (got \(pureLeftRetention) dB)"
        )
        #expect(
            pureLeftCorrelation > 0.95,
            "Pure uncorrelated hard-L waveform should remain highly correlated (got r=\(pureLeftCorrelation))"
        )
        #expect(
            pureRightLeakDB < -40.0,
            "Pure uncorrelated hard-R channel should be deeply suppressed (got \(pureRightLeakDB) dB)"
        )

        // Build full mix: hard-L guitar + hard-R guitar + equal-RMS in-phase center vocal.
        let centerScale = Float(sqrt(0.5))
        var inLeft = [Float](repeating: 0, count: totalFrames)
        var inRight = [Float](repeating: 0, count: totalFrames)
        for index in 0..<totalFrames {
            let centerSample = centerVocal[index] * centerScale
            inLeft[index] = guitarL[index] + centerSample
            inRight[index] = guitarR[index] + centerSample
        }

        // 1. Hard-L Isolate (pan = -1.0, width = 0.35) on full mix
        let leftProcessor = SpatialIsolationProcessor(
            parameters: SpatialParameters(pan: -1.0, width: 0.35, mode: .isolate, depth: 1.0)
        )
        let leftPipeline = try StereoSTFTPipeline(spectralProcessor: leftProcessor)
        let (isoLL, isoLR) = runPipeline(leftPipeline, left: inLeft, right: inRight, blockSize: 512)

        let leftRetention = projectedGainDB(
            output: isoLL,
            reference: guitarL,
            delay: delay,
            range: steadyRange
        )
        let leftCorrelation = normalizedCorrelation(
            output: isoLL,
            reference: guitarL,
            delay: delay,
            range: steadyRange
        )
        let rightChannelLeakDB = powerRatioDB(
            signalPower(isoLR, range: (steadyRange.lowerBound + delay)..<(steadyRange.upperBound + delay)),
            reference: signalPower(guitarR, range: steadyRange)
        )
        let centerLeakLeftGain = projectedAmplitudeGain(
            output: isoLL,
            reference: centerVocal,
            delay: delay,
            range: steadyRange
        )
        let centerLeakRightGain = projectedAmplitudeGain(
            output: isoLR,
            reference: centerVocal,
            delay: delay,
            range: steadyRange
        )
        // Reference center vocal has amplitude `centerScale` in each channel (total power = 1.0 * P_vocal).
        let centerLeakPowerRatio =
            centerLeakLeftGain * centerLeakLeftGain + centerLeakRightGain * centerLeakRightGain
        let centerRejectionDB = powerRatioDB(centerLeakPowerRatio, reference: 1.0)

        #expect(
            leftRetention > -3.2,
            "Hard-L guitar should be preserved cleanly even with overlapping center vocal (got \(leftRetention) dB)"
        )
        #expect(
            leftCorrelation > 0.85,
            "Extracted left guitar waveform should closely track original guitarL (got r=\(leftCorrelation))"
        )
        #expect(
            rightChannelLeakDB < -35.0,
            "Hard-R channel should be strongly suppressed when isolating hard-L (got \(rightChannelLeakDB) dB)"
        )
        #expect(
            centerRejectionDB < -15.0,
            "Center vocal should be strongly attenuated during hard-L isolate (got \(centerRejectionDB) dB)"
        )

        // 2. Hard-R Isolate (pan = +1.0, width = 0.35) symmetry check
        let rightProcessor = SpatialIsolationProcessor(
            parameters: SpatialParameters(pan: 1.0, width: 0.35, mode: .isolate, depth: 1.0)
        )
        let rightPipeline = try StereoSTFTPipeline(spectralProcessor: rightProcessor)
        let (isoRL, isoRR) = runPipeline(rightPipeline, left: inLeft, right: inRight, blockSize: 512)

        let rightRetention = projectedGainDB(
            output: isoRR,
            reference: guitarR,
            delay: delay,
            range: steadyRange
        )
        let leftChannelLeakDB = powerRatioDB(
            signalPower(isoRL, range: (steadyRange.lowerBound + delay)..<(steadyRange.upperBound + delay)),
            reference: signalPower(guitarL, range: steadyRange)
        )
        #expect(
            rightRetention > -3.2,
            "Hard-R guitar should be preserved cleanly even with overlapping center vocal (got \(rightRetention) dB)"
        )
        #expect(
            leftChannelLeakDB < -35.0,
            "Hard-L channel should be strongly suppressed when isolating hard-R (got \(leftChannelLeakDB) dB)"
        )

        // 3. Center Cut (pan = 0.0, width = 0.35, mode = .cut) vs Hard-L Isolate guitar quality parity
        let centerCutProcessor = SpatialIsolationProcessor(
            parameters: SpatialParameters(pan: 0.0, width: 0.35, mode: .cut, depth: 1.0)
        )
        let centerCutPipeline = try StereoSTFTPipeline(spectralProcessor: centerCutProcessor)
        let (ccL, ccR) = runPipeline(centerCutPipeline, left: inLeft, right: inRight, blockSize: 512)
        let ccLeftGuitarDB = projectedGainDB(output: ccL, reference: guitarL, delay: delay, range: steadyRange)
        let ccRightGuitarDB = projectedGainDB(output: ccR, reference: guitarR, delay: delay, range: steadyRange)
        let ccCenterL = projectedAmplitudeGain(output: ccL, reference: centerVocal, delay: delay, range: steadyRange)
        let ccCenterR = projectedAmplitudeGain(output: ccR, reference: centerVocal, delay: delay, range: steadyRange)
        let ccCenterDB = powerRatioDB(ccCenterL * ccCenterL + ccCenterR * ccCenterR, reference: 1.0)
        #expect(ccLeftGuitarDB > -3.2, "Center Cut should keep left guitar (got \(ccLeftGuitarDB) dB)")
        #expect(ccRightGuitarDB > -3.2, "Center Cut should keep right guitar (got \(ccRightGuitarDB) dB)")
        #expect(ccCenterDB < -15.0, "Center Cut should suppress center vocal (got \(ccCenterDB) dB)")
        #expect(
            abs(leftRetention - ccLeftGuitarDB) < 1.2,
            "Hard-L Isolate (\(leftRetention) dB) should stay close to Center Cut left guitar clarity (\(ccLeftGuitarDB) dB)"
        )

        // 4. Built-in Left Guitar preset settings (pan = -0.90, width = 0.60, HPF 100 Hz) work cleanly on hard-L/R tracks
        let presetProcessor = SpatialIsolationProcessor(
            parameters: SpatialParameters(
                pan: -0.90,
                width: 0.60,
                mode: .isolate,
                depth: 1.0,
                hpfEnabled: true,
                hpfFrequencyHz: 100.0
            )
        )
        let presetPipeline = try StereoSTFTPipeline(spectralProcessor: presetProcessor)
        let (presetL, presetR) = runPipeline(presetPipeline, left: inLeft, right: inRight, blockSize: 512)
        let presetLeftRetention = projectedGainDB(
            output: presetL,
            reference: guitarL,
            delay: delay,
            range: steadyRange
        )
        let presetRightLeakDB = powerRatioDB(
            signalPower(presetR, range: (steadyRange.lowerBound + delay)..<(steadyRange.upperBound + delay)),
            reference: signalPower(guitarR, range: steadyRange)
        )
        let presetCenterL = projectedAmplitudeGain(
            output: presetL,
            reference: centerVocal,
            delay: delay,
            range: steadyRange
        )
        let presetCenterR = projectedAmplitudeGain(
            output: presetR,
            reference: centerVocal,
            delay: delay,
            range: steadyRange
        )
        let presetCenterDB = powerRatioDB(presetCenterL * presetCenterL + presetCenterR * presetCenterR, reference: 1.0)
        #expect(
            presetLeftRetention > -4.5,
            "Left Guitar preset should retain hard-L guitar cleanly (got \(presetLeftRetention) dB)"
        )
        #expect(
            presetRightLeakDB < -30.0,
            "Left Guitar preset should suppress hard-R guitar strongly (got \(presetRightLeakDB) dB)"
        )
        #expect(
            presetCenterDB < -15.0,
            "Left Guitar preset should suppress center vocal strongly (got \(presetCenterDB) dB)"
        )

        // 5. Frame-to-frame effective gain stability on broadband uncorrelated double-tracked guitars
        let gainStability = try measureFrameToFrameGainDelta(
            left: guitarL,
            right: guitarR,
            parameters: SpatialParameters(pan: -1.0, width: 0.35, mode: .isolate, depth: 1.0)
        )
        #expect(
            gainStability.meanGainL > 0.85,
            "Mean active-bin left gain should remain near unity on double-tracked guitars (got \(gainStability.meanGainL))"
        )
        #expect(
            gainStability.meanAbsDeltaL < 0.06,
            "Frame-to-frame left gain fluctuation should stay low to avoid musical noise (got \(gainStability.meanAbsDeltaL))"
        )
        #expect(
            gainStability.meanGainR < 0.02,
            "Mean active-bin right gain should stay near zero on hard-L isolate (got \(gainStability.meanGainR))"
        )
    }

    @Test("Reset clears covariance smoothing history completely across disparate signals")
    func resetClearsCovarianceHistory() throws {
        let totalFrames = 24_576
        let centerTone = PannedTone(label: "center", pan: 0.0, frequencyHz: 1_000.0, amplitude: 0.5)
        let (centerL, centerR) = synthesizeStereoScene(tones: [centerTone], frameCount: totalFrames)
        let guitarL = synthesizeDistortedGuitar(seed: 0xABCD_0001, detuneRatio: 1.0, frameCount: totalFrames)
        let guitarR = synthesizeDistortedGuitar(seed: 0xABCD_0002, detuneRatio: 1.004, frameCount: totalFrames)

        let params = SpatialParameters(pan: -1.0, width: 0.35, mode: .isolate, depth: 1.0)

        // Prime a processor with correlated center audio, reset it, then process double-tracked guitars.
        let reusedProcessor = SpatialIsolationProcessor(parameters: params)
        let reusedPipeline = try StereoSTFTPipeline(spectralProcessor: reusedProcessor)
        _ = runPipeline(reusedPipeline, left: centerL, right: centerR, blockSize: 512)
        reusedPipeline.reset()
        let (reusedL, reusedR) = runPipeline(reusedPipeline, left: guitarL, right: guitarR, blockSize: 512)

        // Compare bit-for-bit against a brand-new processor with zero prior history.
        let freshProcessor = SpatialIsolationProcessor(parameters: params)
        let freshPipeline = try StereoSTFTPipeline(spectralProcessor: freshProcessor)
        let (freshL, freshR) = runPipeline(freshPipeline, left: guitarL, right: guitarR, blockSize: 512)

        #expect(reusedL == freshL)
        #expect(reusedR == freshR)
    }

    @Test("Maintains double-track isolation quality across 1024, 2048, and 4096 FFT sizes")
    func doubleTrackIsolationAcrossFFTSizes() throws {
        let totalFrames = 65_536
        let guitarL = synthesizeDistortedGuitar(seed: 0x5555_0001, detuneRatio: 1.0, frameCount: totalFrames)
        let guitarR = synthesizeDistortedGuitar(seed: 0x5555_0002, detuneRatio: 1.003, frameCount: totalFrames)
        let centerVocal = synthesizeCenterVocal(frameCount: totalFrames)
        let centerScale = Float(sqrt(0.5))
        var inLeft = [Float](repeating: 0, count: totalFrames)
        var inRight = [Float](repeating: 0, count: totalFrames)
        for index in 0..<totalFrames {
            let c = centerVocal[index] * centerScale
            inLeft[index] = guitarL[index] + c
            inRight[index] = guitarR[index] + c
        }

        let configs = [
            DSPConfiguration(fftSize: 1024, hopSize: 256),
            DSPConfiguration(fftSize: 2048, hopSize: 512),
            DSPConfiguration(fftSize: 4096, hopSize: 1024),
        ]

        for config in configs {
            let processor = SpatialIsolationProcessor(
                parameters: SpatialParameters(pan: -1.0, width: 0.35, mode: .isolate, depth: 1.0),
                fftSize: config.fftSize
            )
            let pipeline = try StereoSTFTPipeline(configuration: config, spectralProcessor: processor)
            let (outL, outR) = runPipeline(pipeline, left: inLeft, right: inRight, blockSize: config.hopSize)
            let delay = pipeline.latencySamples
            let range = 12_288..<(totalFrames - delay - 2_048)

            let leftRetention = projectedGainDB(output: outL, reference: guitarL, delay: delay, range: range)
            let rightLeakDB = powerRatioDB(
                signalPower(outR, range: (range.lowerBound + delay)..<(range.upperBound + delay)),
                reference: signalPower(guitarR, range: range)
            )
            #expect(leftRetention > -3.2, "FFT \(config.fftSize): L retention was \(leftRetention) dB")
            #expect(rightLeakDB < -35.0, "FFT \(config.fftSize): R leak was \(rightLeakDB) dB")
        }
    }

    @Test("StereoCovarianceEstimator tracks coherence, pan, reset, and out-of-capacity fallback safely")
    func stereoCovarianceEstimatorCharacteristics() {
        let estimator = StereoCovarianceEstimator(maxBinCount: 16, timeConstantSeconds: 0.05)
        let binCount = 16
        var lRe = [Float](repeating: 0, count: binCount)
        var lIm = [Float](repeating: 0, count: binCount)
        var rRe = [Float](repeating: 0, count: binCount)
        var rIm = [Float](repeating: 0, count: binCount)

        // Bin 4..6: in-phase mid-left (pan = -0.5); Bin 10..12: anti-phase equal magnitude.
        let theta = Float((-0.5 + 1.0) * (Double.pi * 0.25))
        for bin in 4...6 {
            lRe[bin] = cos(theta)
            rRe[bin] = sin(theta)
        }
        for bin in 10...12 {
            lRe[bin] = 0.7
            rRe[bin] = -0.7
        }

        lRe.withUnsafeMutableBufferPointer { lRePtr in
            lIm.withUnsafeMutableBufferPointer { lImPtr in
                rRe.withUnsafeMutableBufferPointer { rRePtr in
                    rIm.withUnsafeMutableBufferPointer { rImPtr in
                        guard let lReBase = lRePtr.baseAddress,
                            let lImBase = lImPtr.baseAddress,
                            let rReBase = rRePtr.baseAddress,
                            let rImBase = rImPtr.baseAddress
                        else {
                            return
                        }
                        let spectrum = StereoSpectrumBuffers(
                            binCount: binCount,
                            fftSize: 30,
                            hopSize: 512,
                            sampleRate: 48_000,
                            leftReal: lReBase,
                            leftImag: lImBase,
                            rightReal: rReBase,
                            rightImag: rImBase
                        )
                        estimator.update(from: spectrum)

                        let inPhase = estimator.decompose(
                            bin: 5,
                            binCount: binCount,
                            fallbackLeftReal: lRePtr[5],
                            fallbackLeftImag: lImPtr[5],
                            fallbackRightReal: rRePtr[5],
                            fallbackRightImag: rImPtr[5]
                        )
                        #expect(abs(inPhase.coherence - 1.0) < 1e-4)
                        #expect(abs(inPhase.correlatedPan - (-0.5)) < 1e-4)

                        let antiPhase = estimator.decompose(
                            bin: 11,
                            binCount: binCount,
                            fallbackLeftReal: lRePtr[11],
                            fallbackLeftImag: lImPtr[11],
                            fallbackRightReal: rRePtr[11],
                            fallbackRightImag: rImPtr[11]
                        )
                        #expect(antiPhase.coherence == 0.0)

                        // Out-of-capacity bin falls back to instantaneous coherence/pan without crashing.
                        let fallback = estimator.decompose(
                            bin: estimator.capacity + 10,
                            binCount: estimator.capacity + 20,
                            fallbackLeftReal: 1.0,
                            fallbackLeftImag: 0.0,
                            fallbackRightReal: 1.0,
                            fallbackRightImag: 0.0
                        )
                        #expect(abs(fallback.coherence - 1.0) < 1e-4)
                        #expect(abs(fallback.correlatedPan) < 1e-4)

                        // Reset clears all accumulated covariance state cleanly.
                        estimator.reset()
                        let afterReset = estimator.decompose(
                            bin: 5,
                            binCount: binCount,
                            fallbackLeftReal: 0,
                            fallbackLeftImag: 0,
                            fallbackRightReal: 0,
                            fallbackRightImag: 0
                        )
                        #expect(afterReset.coherence == 0.0)
                        #expect(afterReset.correlatedPan == 0.0)
                    }
                }
            }
        }
    }

    // MARK: - Double-Track Synthesis & Metrics Helpers

    /// Synthesizes a deterministic band-limited broadband signal (~190 Hz - 3.5 kHz) with independent phase per seed.
    private func synthesizeBroadbandBandlimited(seed: UInt64, frameCount: Int) -> [Float] {
        var state = seed
        var raw = [Double](repeating: 0.0, count: frameCount)
        var lpState = 0.0
        var hpPrevIn = 0.0
        var hpState = 0.0
        let lpAlpha = 0.35
        let hpAlpha = 0.975
        for index in 0..<frameCount {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let unit = Double((state >> 33) & 0xFFFF_FFFF) / Double(UInt32.max) * 2.0 - 1.0
            hpState = hpAlpha * (hpState + unit - hpPrevIn)
            hpPrevIn = unit
            lpState += lpAlpha * (hpState - lpState)
            raw[index] = lpState
        }
        let rms = sqrt(raw.reduce(0.0) { $0 + $1 * $1 } / Double(max(1, frameCount)))
        let scale = rms > 1e-9 ? Float(0.18 / rms) : 0.0
        return raw.map { Float($0) * scale }
    }

    /// Synthesizes a deterministic broadband distorted electric guitar signal (~180 Hz - 4.5 kHz)
    /// combining power-chord harmonics with band-shaped broadband pick/amp noise through soft clipping.
    private func synthesizeDistortedGuitar(
        seed: UInt64,
        detuneRatio: Double,
        frameCount: Int,
        sampleRate: Double = SpatialIsolationProcessorTests.sampleRate
    ) -> [Float] {
        var state = seed
        func nextUniform() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double((state >> 33) & 0xFFFF_FFFF) / Double(UInt32.max) * 2.0 - 1.0
        }

        // Power chord notes (E2/B2/E3) with independent random initial phases per take.
        let chordFreqs = [82.41, 123.47, 164.81, 246.94, 329.63].map { $0 * detuneRatio }
        let phases = chordFreqs.map { _ in nextUniform() * Double.pi }

        var raw = [Double](repeating: 0.0, count: frameCount)
        var lpState = 0.0
        var hpPrevIn = 0.0
        var hpState = 0.0
        let lpAlpha = 0.35  // ~3.5 kHz cabinet rolloff
        let hpAlpha = 0.975  // ~190 Hz low-cut

        for index in 0..<frameCount {
            let t = Double(index) / sampleRate
            var chord = 0.0
            for (idx, freq) in chordFreqs.enumerated() {
                chord += sin(2.0 * Double.pi * freq * t + phases[idx]) * (0.28 / Double(idx + 1).squareRoot())
            }
            let noise = nextUniform() * 0.45
            let driven = tanh(3.2 * (chord + noise))

            // Band-shape through a simple cabinet-like HPF + LPF.
            hpState = hpAlpha * (hpState + driven - hpPrevIn)
            hpPrevIn = driven
            lpState += lpAlpha * (hpState - lpState)
            raw[index] = lpState
        }

        // Normalize to fixed RMS (~0.18) so L and R guitars have matched broadband energy.
        let rms = sqrt(raw.reduce(0.0) { $0 + $1 * $1 } / Double(max(1, frameCount)))
        let scale = rms > 1e-9 ? Float(0.18 / rms) : 0.0
        return raw.map { Float($0) * scale }
    }

    /// Synthesizes a deterministic harmonic center vocal signal (fundamental + formant-weighted overtones).
    private func synthesizeCenterVocal(
        frameCount: Int,
        sampleRate: Double = SpatialIsolationProcessorTests.sampleRate
    ) -> [Float] {
        let fundamental = 261.63  // C4
        let harmonicWeights: [(order: Int, weight: Double)] = [
            (1, 0.45),
            (2, 0.70),
            (3, 1.00),
            (4, 0.80),
            (5, 0.50),
            (6, 0.35),
            (7, 0.25),
            (8, 0.20),
            (10, 0.15),
        ]

        var raw = [Double](repeating: 0.0, count: frameCount)
        for index in 0..<frameCount {
            let t = Double(index) / sampleRate
            var value = 0.0
            for harmonic in harmonicWeights {
                value += harmonic.weight * sin(2.0 * Double.pi * fundamental * Double(harmonic.order) * t)
            }
            raw[index] = value
        }

        let rms = sqrt(raw.reduce(0.0) { $0 + $1 * $1 } / Double(max(1, frameCount)))
        let scale = rms > 1e-9 ? Float(0.18 / rms) : 0.0
        return raw.map { Float($0) * scale }
    }

    private func signalPower(_ samples: [Float], range: Range<Int>) -> Double {
        guard !range.isEmpty else { return 0.0 }
        var sum = 0.0
        for index in range {
            let v = Double(samples[index])
            sum += v * v
        }
        return sum / Double(range.count)
    }

    private func projectedAmplitudeGain(
        output: [Float],
        reference: [Float],
        delay: Int,
        range: Range<Int>
    ) -> Double {
        var dot = 0.0
        var refPower = 0.0
        for index in range {
            let r = Double(reference[index])
            let y = Double(output[index + delay])
            dot += y * r
            refPower += r * r
        }
        guard refPower > 1e-20 else { return 0.0 }
        return dot / refPower
    }

    private func projectedGainDB(
        output: [Float],
        reference: [Float],
        delay: Int,
        range: Range<Int>
    ) -> Double {
        let gain = abs(projectedAmplitudeGain(output: output, reference: reference, delay: delay, range: range))
        return 20.0 * log10(max(gain, 1e-10))
    }

    private func normalizedCorrelation(
        output: [Float],
        reference: [Float],
        delay: Int,
        range: Range<Int>
    ) -> Double {
        var dot = 0.0
        var refSq = 0.0
        var outSq = 0.0
        for index in range {
            let r = Double(reference[index])
            let y = Double(output[index + delay])
            dot += y * r
            refSq += r * r
            outSq += y * y
        }
        let denom = sqrt(refSq * outSq)
        guard denom > 1e-20 else { return 0.0 }
        return dot / denom
    }

    /// Measures per-bin effective amplitude gains and hop-to-hop gain deltas on active frequency bins.
    private func measureFrameToFrameGainDelta(
        left: [Float],
        right: [Float],
        parameters: SpatialParameters
    ) throws -> (meanGainL: Double, meanGainR: Double, meanAbsDeltaL: Double) {
        let processor = SpatialIsolationProcessor(parameters: parameters, smoothingFactor: 1.0)
        let pipeline = try StereoSTFTPipeline()
        let totalFrames = min(left.count, right.count)
        var outL = [Float](repeating: 0, count: totalFrames)
        var outR = [Float](repeating: 0, count: totalFrames)

        let binCount = pipeline.configuration.binCount
        var prevGainL = [Double](repeating: 0, count: binCount)
        var hasPrev = [Bool](repeating: false, count: binCount)
        var frameIndex = 0
        var gainLSum = 0.0
        var gainRSum = 0.0
        var gainCount = 0
        var deltaSum = 0.0
        var deltaCount = 0

        // Inspect 200 Hz - 4.5 kHz active guitar band after initial 20-hop settle period.
        let minBin = Int((200.0 / (Self.sampleRate / Double(pipeline.configuration.fftSize))).rounded())
        let maxBin = min(
            binCount - 1,
            Int((4_500.0 / (Self.sampleRate / Double(pipeline.configuration.fftSize))).rounded())
        )
        var preMagL = [Float](repeating: 0, count: binCount)
        var preMagR = [Float](repeating: 0, count: binCount)

        left.withUnsafeBufferPointer { lPtr in
            right.withUnsafeBufferPointer { rPtr in
                outL.withUnsafeMutableBufferPointer { olPtr in
                    outR.withUnsafeMutableBufferPointer { orPtr in
                        guard let lBase = lPtr.baseAddress,
                            let rBase = rPtr.baseAddress,
                            let olBase = olPtr.baseAddress,
                            let orBase = orPtr.baseAddress
                        else {
                            return
                        }
                        pipeline.process(
                            inputLeft: lBase,
                            inputRight: rBase,
                            outputLeft: olBase,
                            outputRight: orBase,
                            frameCount: totalFrames
                        ) { spectrum in
                            for bin in minBin...maxBin {
                                let lRe = spectrum.leftReal[bin]
                                let lIm = spectrum.leftImag[bin]
                                let rRe = spectrum.rightReal[bin]
                                let rIm = spectrum.rightImag[bin]
                                preMagL[bin] = sqrt(lRe * lRe + lIm * lIm)
                                preMagR[bin] = sqrt(rRe * rRe + rIm * rIm)
                            }
                            processor.processSpectrum(spectrum)
                            if frameIndex >= 20 {
                                for bin in minBin...maxBin {
                                    let inML = Double(preMagL[bin])
                                    let inMR = Double(preMagR[bin])
                                    guard inML > 1e-3, inMR > 1e-3 else {
                                        continue
                                    }
                                    let outML = sqrt(
                                        Double(spectrum.leftReal[bin]) * Double(spectrum.leftReal[bin])
                                            + Double(spectrum.leftImag[bin]) * Double(spectrum.leftImag[bin])
                                    )
                                    let outMR = sqrt(
                                        Double(spectrum.rightReal[bin]) * Double(spectrum.rightReal[bin])
                                            + Double(spectrum.rightImag[bin]) * Double(spectrum.rightImag[bin])
                                    )
                                    let gL = outML / inML
                                    let gR = outMR / inMR
                                    gainLSum += gL
                                    gainRSum += gR
                                    gainCount += 1
                                    if hasPrev[bin] {
                                        deltaSum += abs(gL - prevGainL[bin])
                                        deltaCount += 1
                                    }
                                    prevGainL[bin] = gL
                                    hasPrev[bin] = true
                                }
                            }
                            frameIndex += 1
                        }
                    }
                }
            }
        }

        return (
            meanGainL: gainCount > 0 ? gainLSum / Double(gainCount) : 0.0,
            meanGainR: gainCount > 0 ? gainRSum / Double(gainCount) : 0.0,
            meanAbsDeltaL: deltaCount > 0 ? deltaSum / Double(deltaCount) : 0.0
        )
    }
}
