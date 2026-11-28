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

    // MARK: - Signal Synthesis & Analysis Helpers

    private func synthesizeStereoScene(
        tones: [PannedTone],
        frameCount: Int
    ) -> (left: [Float], right: [Float]) {
        var left = [Float](repeating: 0, count: frameCount)
        var right = [Float](repeating: 0, count: frameCount)

        for tone in tones {
            let theta = Double(tone.pan + 1.0) * (Double.pi * 0.25)
            let leftGain = Double(tone.amplitude) * cos(theta)
            let rightGain = Double(tone.amplitude) * sin(theta)
            let omega = 2.0 * Double.pi * tone.frequencyHz / Self.sampleRate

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
        range: Range<Int>
    ) -> Double {
        let count = range.count
        guard count > 0 else {
            return 0.0
        }
        let omega = 2.0 * Double.pi * frequencyHz / Self.sampleRate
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
        range: Range<Int>
    ) -> Double {
        monoTonePower(samples: left, frequencyHz: frequencyHz, range: range)
            + monoTonePower(samples: right, frequencyHz: frequencyHz, range: range)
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
}
