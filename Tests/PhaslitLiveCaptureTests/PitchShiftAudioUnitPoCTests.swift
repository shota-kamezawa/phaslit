import Accelerate
import AudioToolbox
import CoreAudio
import Foundation
import PhaslitDSP
import Testing

@Suite("PitchShift Audio Unit PoC Tests")
struct PitchShiftAudioUnitPoCTests {
    @Test("NewTimePitch runs 1:1 push-to-pull AudioUnitRender across fixed and variable frame lengths")
    func newTimePitchFixedAndVariableFrameLengths() throws {
        let sampleRate = 48_000.0
        let totalFrames = 48_000
        let input = makeSineWave(frequencyHz: 440.0, amplitude: 0.5, sampleRate: sampleRate, frameCount: totalFrames)
        let expectedHz = 440.0 * pow(2.0, 2.0 / 12.0)

        for blockSizes in [[512], [128, 256, 512, 1024]] {
            let harness = try PitchShiftAUHarness(candidate: .newTimePitch, sampleRate: sampleRate)
            try harness.setPitch(semitones: 2)
            let result = harness.processStream(left: input, right: input, blockSizes: blockSizes)

            #expect(result.errorCount == 0)
            #expect(harness.pullStats.mismatchedPullCount == 0)
            #expect(harness.pullStats.underrunCount == 0)
            #expect(harness.pullStats.totalPulledFrames == UInt64(totalFrames))
            #expect(allFinite(result.left))
            #expect(allFinite(result.right))

            let steady = result.left[24_576..<(24_576 + 16_384)]
            let spectrum = analyzeSpectrum(steady, sampleRate: sampleRate)
            let centsError = abs(1200.0 * log2(spectrum.peakHz / expectedHz))
            #expect(centsError < 1.0)
        }
    }

    @Test("NewTimePitch shifts sine waves and polyphonic chords accurately across -12 to +12 semitones")
    func newTimePitchFrequencyAccuracyAndPolyphony() throws {
        let sampleRate = 48_000.0
        let totalFrames = 65_536
        let sine440 = makeSineWave(frequencyHz: 440.0, amplitude: 0.5, sampleRate: sampleRate, frameCount: totalFrames)
        let inputRMS = computeRMS(sine440[...])

        for semitones in [-12, -2, -1, 0, 1, 2, 12] {
            let harness = try PitchShiftAUHarness(candidate: .newTimePitch, sampleRate: sampleRate)
            try harness.setPitch(semitones: semitones)
            let result = harness.processStream(left: sine440, right: sine440, blockSizes: [512])

            #expect(result.errorCount == 0)
            #expect(allFinite(result.left))
            #expect(allFinite(result.right))

            let steady = result.left[24_576..<(24_576 + 32_768)]
            let spectrum = analyzeSpectrum(steady, sampleRate: sampleRate)
            let expectedHz = 440.0 * pow(2.0, Double(semitones) / 12.0)
            let centsError = abs(1200.0 * log2(spectrum.peakHz / expectedHz))
            let snrDB = computeToneSNRDB(
                magnitudes: spectrum.magnitudes,
                binHz: spectrum.binHz,
                targetFrequencies: [expectedHz]
            )
            let gainDB = 20.0 * log10(max(1e-12, computeRMS(steady)) / inputRMS)

            #expect(centsError < 1.0)
            #expect(snrDB > 65.0)
            #expect(abs(gainDB) < 2.5)
        }

        // Polyphonic A-major triad (220 Hz, 277.18 Hz, 329.63 Hz)
        let baseFreqs = [220.0, 220.0 * pow(2.0, 4.0 / 12.0), 220.0 * pow(2.0, 7.0 / 12.0)]
        let chord = (0..<totalFrames).map { index -> Float in
            let t = Double(index) / sampleRate
            let sum = baseFreqs.reduce(0.0) { $0 + sin(2.0 * Double.pi * $1 * t) }
            return Float(0.25 * sum)
        }

        for semitones in [-12, -2, 2, 12] {
            let harness = try PitchShiftAUHarness(candidate: .newTimePitch, sampleRate: sampleRate)
            try harness.setPitch(semitones: semitones)
            let result = harness.processStream(left: chord, right: chord, blockSizes: [512])
            #expect(result.errorCount == 0)

            let steady = result.left[24_576..<(24_576 + 32_768)]
            let spectrum = analyzeSpectrum(steady, sampleRate: sampleRate)
            let ratio = pow(2.0, Double(semitones) / 12.0)
            let expectedFreqs = baseFreqs.map { $0 * ratio }
            let chordSNR = computeToneSNRDB(
                magnitudes: spectrum.magnitudes,
                binHz: spectrum.binHz,
                targetFrequencies: expectedFreqs
            )
            #expect(chordSNR > 55.0)

            for expected in expectedFreqs {
                let measured = findLocalPeakHz(
                    magnitudes: spectrum.magnitudes,
                    binHz: spectrum.binHz,
                    aroundHz: expected,
                    halfWindowHz: 10.0
                )
                let partialCentsError = abs(1200.0 * log2(measured / expected))
                #expect(partialCentsError < 5.0)
            }
        }
    }

    @Test("NewTimePitch preserves stereo separation, intermediate panning, and center coherence")
    func newTimePitchStereoSeparationAndPanning() throws {
        let sampleRate = 48_000.0
        let totalFrames = 65_536
        let sine440 = makeSineWave(frequencyHz: 440.0, amplitude: 0.5, sampleRate: sampleRate, frameCount: totalFrames)
        let sine713 = makeSineWave(frequencyHz: 713.0, amplitude: 0.5, sampleRate: sampleRate, frameCount: totalFrames)
        let silence = [Float](repeating: 0, count: totalFrames)

        // Constant-power pan = -0.5 -> L = cos(pi/8), R = sin(pi/8)
        let panL = Float(cos(Double.pi / 8.0))
        let panR = Float(sin(Double.pi / 8.0))
        let expectedPanDB = 20.0 * log10(Double(panL) / Double(panR))
        let pannedLeft = sine440.map { $0 * panL }
        let pannedRight = sine440.map { $0 * panR }

        for semitones in [-12, -2, -1, 0, 1, 2, 12] {
            let ratio = pow(2.0, Double(semitones) / 12.0)

            // Hard-left only -> zero crosstalk into right channel
            let hardLeftAU = try PitchShiftAUHarness(candidate: .newTimePitch, sampleRate: sampleRate)
            try hardLeftAU.setPitch(semitones: semitones)
            let hardLeftOut = hardLeftAU.processStream(left: sine440, right: silence, blockSizes: [512])
            let leftRMS = computeRMS(hardLeftOut.left[24_576..<(24_576 + 32_768)])
            let rightRMS = computeRMS(hardLeftOut.right[24_576..<(24_576 + 32_768)])
            let hardSepDB = 20.0 * log10(max(1e-12, leftRMS) / max(1e-12, rightRMS))
            #expect(hardSepDB > 80.0)

            // Dual non-harmonic stereo (440 Hz L / 713 Hz R)
            let dualAU = try PitchShiftAUHarness(candidate: .newTimePitch, sampleRate: sampleRate)
            try dualAU.setPitch(semitones: semitones)
            let dualOut = dualAU.processStream(left: sine440, right: sine713, blockSizes: [512])
            let specL = analyzeSpectrum(dualOut.left[24_576..<(24_576 + 32_768)], sampleRate: sampleRate)
            let specR = analyzeSpectrum(dualOut.right[24_576..<(24_576 + 32_768)], sampleRate: sampleRate)
            let targetMag = localPeakMagnitude(
                magnitudes: specL.magnitudes, binHz: specL.binHz, aroundHz: 440.0 * ratio, halfWindowHz: 8.0)
            let leakMag = localPeakMagnitude(
                magnitudes: specL.magnitudes, binHz: specL.binHz, aroundHz: 713.0 * ratio, halfWindowHz: 8.0)
            let dualIsoDB = 20.0 * log10(max(1e-12, targetMag) / max(1e-12, leakMag))
            #expect(dualIsoDB > 80.0)
            #expect(abs(1200.0 * log2(specL.peakHz / (440.0 * ratio))) < 1.0)
            #expect(abs(1200.0 * log2(specR.peakHz / (713.0 * ratio))) < 1.0)

            // Intermediate pan (-0.5)
            let panAU = try PitchShiftAUHarness(candidate: .newTimePitch, sampleRate: sampleRate)
            try panAU.setPitch(semitones: semitones)
            let panOut = panAU.processStream(left: pannedLeft, right: pannedRight, blockSizes: [512])
            let panRatioDB =
                20.0
                * log10(
                    max(1e-12, computeRMS(panOut.left[24_576..<(24_576 + 32_768)]))
                        / max(1e-12, computeRMS(panOut.right[24_576..<(24_576 + 32_768)]))
                )
            #expect(abs(panRatioDB - expectedPanDB) < 0.5)

            // Center (L == R) coherence
            let centerAU = try PitchShiftAUHarness(candidate: .newTimePitch, sampleRate: sampleRate)
            try centerAU.setPitch(semitones: semitones)
            let centerOut = centerAU.processStream(left: sine440, right: sine440, blockSizes: [512])
            let corr = computeCorrelation(
                centerOut.left[24_576..<(24_576 + 32_768)],
                centerOut.right[24_576..<(24_576 + 32_768)]
            )
            #expect(corr > 0.999)
        }
    }

    @Test("Post-StereoSTFTPipeline integration preserves spatial isolation and shifts isolated frequencies")
    func postSTFTPipelineSpatialIsolationAndPitchShift() throws {
        let sampleRate = 48_000.0
        let totalFrames = 65_536
        let blockSize = 512
        let leftFreq = 468.75  // Bin 20 at 48 kHz / 2048
        let centerFreq = 1_125.0  // Bin 48 at 48 kHz / 2048
        let rightFreq = 1_687.5  // Bin 72 at 48 kHz / 2048

        // Synthesize 3-source stereo mix: Hard-Left + Center + Hard-Right
        var mixLeft = [Float](repeating: 0, count: totalFrames)
        var mixRight = [Float](repeating: 0, count: totalFrames)
        let centerGain = Float(1.0 / sqrt(2.0))
        for frame in 0..<totalFrames {
            let t = Double(frame) / sampleRate
            let hardL = Float(0.35 * sin(2.0 * Double.pi * leftFreq * t))
            let center = Float(0.35 * sin(2.0 * Double.pi * centerFreq * t))
            let hardR = Float(0.35 * sin(2.0 * Double.pi * rightFreq * t))
            mixLeft[frame] = hardL + center * centerGain
            mixRight[frame] = hardR + center * centerGain
        }

        func runStage(
            parameters: SpatialParameters,
            semitones: Int,
            candidate: PitchShiftAUHarness.Candidate
        ) throws -> (left: [Float], right: [Float]) {
            let store = SpatialParameterStore(initial: parameters)
            let processor = SpatialIsolationProcessor(parameterStore: store, smoothingFactor: 0.5)
            let pipeline = try StereoSTFTPipeline(
                configuration: DSPConfiguration(fftSize: 2048, hopSize: 512),
                sampleRate: sampleRate,
                spectralProcessor: processor
            )
            let pitchAU = try PitchShiftAUHarness(candidate: candidate, sampleRate: sampleRate)
            try pitchAU.setPitch(semitones: semitones)

            var outLeft = [Float](repeating: 0, count: totalFrames)
            var outRight = [Float](repeating: 0, count: totalFrames)
            var stftLeft = [Float](repeating: 0, count: blockSize)
            var stftRight = [Float](repeating: 0, count: blockSize)

            mixLeft.withUnsafeBufferPointer { inLPtr in
                mixRight.withUnsafeBufferPointer { inRPtr in
                    outLeft.withUnsafeMutableBufferPointer { outLPtr in
                        outRight.withUnsafeMutableBufferPointer { outRPtr in
                            stftLeft.withUnsafeMutableBufferPointer { midLPtr in
                                stftRight.withUnsafeMutableBufferPointer { midRPtr in
                                    guard let inL = inLPtr.baseAddress,
                                        let inR = inRPtr.baseAddress,
                                        let outL = outLPtr.baseAddress,
                                        let outR = outRPtr.baseAddress,
                                        let midL = midLPtr.baseAddress,
                                        let midR = midRPtr.baseAddress
                                    else {
                                        return
                                    }
                                    var offset = 0
                                    while offset < totalFrames {
                                        let count = min(blockSize, totalFrames - offset)
                                        pipeline.process(
                                            inputLeft: inL.advanced(by: offset),
                                            inputRight: inR.advanced(by: offset),
                                            outputLeft: midL,
                                            outputRight: midR,
                                            frameCount: count
                                        )
                                        let status = pitchAU.render(
                                            inputLeft: UnsafePointer(midL),
                                            inputRight: UnsafePointer(midR),
                                            outputLeft: outL.advanced(by: offset),
                                            outputRight: outR.advanced(by: offset),
                                            frameCount: count
                                        )
                                        #expect(status == noErr)
                                        offset += count
                                    }
                                }
                            }
                        }
                    }
                }
            }
            return (outLeft, outRight)
        }

        let steadyRange = 24_576..<(24_576 + 32_768)

        for candidate in [PitchShiftAUHarness.Candidate.newTimePitch, .pitch] {
            // 1. Isolate Center + +2 semitones
            let centerIsolated = try runStage(
                parameters: SpatialParameters(
                    pan: 0.0, width: 0.25, mode: .isolate, depth: 1.0, monoMonitor: false, bypass: false),
                semitones: 2,
                candidate: candidate
            )
            let centerCorr = computeCorrelation(centerIsolated.left[steadyRange], centerIsolated.right[steadyRange])
            let centerSpec = analyzeSpectrum(centerIsolated.left[steadyRange], sampleRate: sampleRate)
            let expectedCenterHz = centerFreq * pow(2.0, 2.0 / 12.0)
            let centerCentsErr = abs(1200.0 * log2(centerSpec.peakHz / expectedCenterHz))
            #expect(centerCorr > 0.99)
            #expect(centerCentsErr < 2.0)

            // 2. Isolate Hard-Left + -2 semitones
            let leftIsolated = try runStage(
                parameters: SpatialParameters(
                    pan: -1.0, width: 0.25, mode: .isolate, depth: 1.0, monoMonitor: false, bypass: false),
                semitones: -2,
                candidate: candidate
            )
            let leftIsoL = computeRMS(leftIsolated.left[steadyRange])
            let leftIsoR = computeRMS(leftIsolated.right[steadyRange])
            let leftSepDB = 20.0 * log10(max(1e-12, leftIsoL) / max(1e-12, leftIsoR))
            let leftSpec = analyzeSpectrum(leftIsolated.left[steadyRange], sampleRate: sampleRate)
            let expectedLeftHz = leftFreq * pow(2.0, -2.0 / 12.0)
            #expect(leftSepDB > 20.0)
            #expect(abs(1200.0 * log2(leftSpec.peakHz / expectedLeftHz)) < 2.0)

            // 3. Cut Center + +12 semitones -> L carries shifted leftFreq, R carries shifted rightFreq, center suppressed
            let centerCut = try runStage(
                parameters: SpatialParameters(
                    pan: 0.0, width: 0.25, mode: .cut, depth: 1.0, monoMonitor: false, bypass: false),
                semitones: 12,
                candidate: candidate
            )
            let cutSpecL = analyzeSpectrum(centerCut.left[steadyRange], sampleRate: sampleRate)
            let cutSpecR = analyzeSpectrum(centerCut.right[steadyRange], sampleRate: sampleRate)
            let shiftedCenterMagL = localPeakMagnitude(
                magnitudes: cutSpecL.magnitudes, binHz: cutSpecL.binHz, aroundHz: centerFreq * 2.0, halfWindowHz: 15.0)
            let shiftedLeftMagL = localPeakMagnitude(
                magnitudes: cutSpecL.magnitudes, binHz: cutSpecL.binHz, aroundHz: leftFreq * 2.0, halfWindowHz: 15.0)
            let centerCutSuppressionDB = 20.0 * log10(max(1e-12, shiftedLeftMagL) / max(1e-12, shiftedCenterMagL))
            #expect(abs(1200.0 * log2(cutSpecL.peakHz / (leftFreq * 2.0))) < 2.0)
            #expect(abs(1200.0 * log2(cutSpecR.peakHz / (rightFreq * 2.0))) < 2.0)
            #expect(centerCutSuppressionDB > 20.0)
        }
    }

    @Test("NewTimePitch kAudioUnitProperty_Latency aligns with impulse response and stays under 100 ms")
    func newTimePitchLatencyAlignment() throws {
        for sampleRate in [44_100.0, 48_000.0] {
            for semitones in [0, -12, -2, 2, 12] {
                let harness = try PitchShiftAUHarness(candidate: .newTimePitch, sampleRate: sampleRate)
                try harness.setPitch(semitones: semitones)

                let propertyLatencyMs = harness.reportedLatencySeconds() * 1000.0
                #expect(propertyLatencyMs > 0.0)
                #expect(propertyLatencyMs < 100.0)

                let impulseIndex = 4096
                var impulse = [Float](repeating: 0, count: 20_480)
                impulse[impulseIndex] = 1.0
                let result = harness.processStream(left: impulse, right: impulse, blockSizes: [512])
                #expect(result.errorCount == 0)

                var peakIndex = impulseIndex
                var peakAmplitude: Float = 0
                for index in impulseIndex..<result.left.count {
                    let magnitude = abs(result.left[index])
                    if magnitude > peakAmplitude {
                        peakAmplitude = magnitude
                        peakIndex = index
                    }
                }
                let measuredLatencyMs = Double(peakIndex - impulseIndex) / sampleRate * 1000.0
                #expect(measuredLatencyMs < 100.0)
                #expect(abs(measuredLatencyMs - propertyLatencyMs) < 2.0)
            }
        }
    }

    @Test("NewTimePitch handles live stepping, AudioUnitReset, 0-semitone crossfade bypass, and 44.1/48 kHz switching")
    func newTimePitchLifecycleBypassDeclickAndSampleRateSwitch() throws {
        let sampleRate = 48_000.0
        let blockSize = 512

        // 1. Live parameter stepping without AudioUnitReset
        do {
            let harness = try PitchShiftAUHarness(candidate: .newTimePitch, sampleRate: sampleRate)
            let steps = [0, 1, 2, -2, 12, -12, 0]
            var rendered: [Float] = []
            var cursor = 0

            for semitones in steps {
                try harness.setPitch(semitones: semitones)
                for _ in 0..<16 {
                    var inBlock = [Float](repeating: 0, count: blockSize)
                    var outLeft = [Float](repeating: 0, count: blockSize)
                    var outRight = [Float](repeating: 0, count: blockSize)
                    for i in 0..<blockSize {
                        inBlock[i] = Float(0.5 * cos(2.0 * Double.pi * 440.0 * Double(cursor + i) / sampleRate))
                    }
                    cursor += blockSize
                    let status: OSStatus = inBlock.withUnsafeBufferPointer { inPtr in
                        outLeft.withUnsafeMutableBufferPointer { outLPtr in
                            outRight.withUnsafeMutableBufferPointer { outRPtr in
                                guard let inBase = inPtr.baseAddress,
                                    let outLBase = outLPtr.baseAddress,
                                    let outRBase = outRPtr.baseAddress
                                else {
                                    return kAudio_ParamError
                                }
                                return harness.render(
                                    inputLeft: inBase,
                                    inputRight: inBase,
                                    outputLeft: outLBase,
                                    outputRight: outRBase,
                                    frameCount: blockSize
                                )
                            }
                        }
                    }
                    #expect(status == noErr)
                    rendered.append(contentsOf: outLeft)
                }
            }
            #expect(allFinite(rendered))
            #expect((rendered.map(abs).max() ?? 0) < 0.75)
            // Skip the initial 4096-sample startup edge (cosine starts at +0.5 from silence at t = 0)
            // and verify all live parameter transitions (+1, +2, -2, +12, -12, 0) stay click-free.
            #expect(maxSampleDelta(rendered[6_144...]) < 0.1)
        }

        // 2. AudioUnitReset clears stale internal delay tail completely
        do {
            let harness = try PitchShiftAUHarness(candidate: .newTimePitch, sampleRate: sampleRate)
            try harness.setPitch(semitones: 5)
            let loud = makeSineWave(frequencyHz: 440.0, amplitude: 0.8, sampleRate: sampleRate, frameCount: 16_384)
            _ = harness.processStream(left: loud, right: loud, blockSizes: [512])

            #expect(harness.reset() == noErr)

            let silence = [Float](repeating: 0, count: 8_192)
            let afterReset = harness.processStream(left: silence, right: silence, blockSizes: [512])
            let residualPeak = afterReset.left.map(abs).max() ?? 0
            #expect(residualPeak == 0.0)
        }

        // 3. Wrapper-level 0-semitone bypass + 5 ms raised-cosine dry<->wet crossfade declick
        do {
            let totalFrames = 72_000
            let switchOn = 24_064  // 47 * 512 (non-zero-crossing cosine sample)
            let switchOff = 48_128  // 94 * 512
            let cosine = (0..<totalFrames).map {
                Float(0.5 * cos(2.0 * Double.pi * 440.0 * Double($0) / sampleRate))
            }

            // Naive instant dry <-> wet switch
            let naiveAU = try PitchShiftAUHarness(candidate: .newTimePitch, sampleRate: sampleRate)
            try naiveAU.setPitch(semitones: 2)
            var naiveOut = [Float](repeating: 0, count: totalFrames)
            for offset in stride(from: 0, to: totalFrames, by: blockSize) {
                let count = min(blockSize, totalFrames - offset)
                if offset == switchOn {
                    _ = naiveAU.reset()
                }
                if offset >= switchOn && offset < switchOff {
                    var wetL = [Float](repeating: 0, count: count)
                    var wetR = [Float](repeating: 0, count: count)
                    cosine.withUnsafeBufferPointer { ptr in
                        guard let base = ptr.baseAddress else { return }
                        _ = naiveAU.render(
                            inputLeft: base.advanced(by: offset),
                            inputRight: base.advanced(by: offset),
                            outputLeft: &wetL,
                            outputRight: &wetR,
                            frameCount: count
                        )
                    }
                    for i in 0..<count { naiveOut[offset + i] = wetL[i] }
                } else {
                    for i in 0..<count { naiveOut[offset + i] = cosine[offset + i] }
                }
            }

            // 5 ms raised-cosine dry <-> wet crossfade
            let fadeAU = try PitchShiftAUHarness(candidate: .newTimePitch, sampleRate: sampleRate)
            try fadeAU.setPitch(semitones: 2)
            var crossfadeOut = [Float](repeating: 0, count: totalFrames)
            let fadeLength = 240  // 5 ms @ 48 kHz
            var fadeIndex = fadeLength
            var previousWet = false

            for offset in stride(from: 0, to: totalFrames, by: blockSize) {
                let count = min(blockSize, totalFrames - offset)
                let isWet = offset >= switchOn && offset < switchOff
                if isWet != previousWet {
                    if isWet {
                        _ = fadeAU.reset()
                    }
                    fadeIndex = 0
                    previousWet = isWet
                }
                var wetL = [Float](repeating: 0, count: count)
                var wetR = [Float](repeating: 0, count: count)
                if isWet || fadeIndex < fadeLength {
                    cosine.withUnsafeBufferPointer { ptr in
                        guard let base = ptr.baseAddress else { return }
                        _ = fadeAU.render(
                            inputLeft: base.advanced(by: offset),
                            inputRight: base.advanced(by: offset),
                            outputLeft: &wetL,
                            outputRight: &wetR,
                            frameCount: count
                        )
                    }
                }
                for i in 0..<count {
                    if fadeIndex < fadeLength {
                        let progress = (Float(fadeIndex) + 0.5) / Float(fadeLength)
                        let fadeOutGain = 0.5 * (1.0 + cos(Float.pi * progress))
                        let fadeInGain = 0.5 * (1.0 - cos(Float.pi * progress))
                        if isWet {
                            crossfadeOut[offset + i] = cosine[offset + i] * fadeOutGain + wetL[i] * fadeInGain
                        } else {
                            crossfadeOut[offset + i] = wetL[i] * fadeOutGain + cosine[offset + i] * fadeInGain
                        }
                        fadeIndex += 1
                    } else {
                        crossfadeOut[offset + i] = isWet ? wetL[i] : cosine[offset + i]
                    }
                }
            }

            let naiveJumpOn = maxSampleDelta(naiveOut[(switchOn - 8)..<(switchOn + 8)])
            let crossfadeJumpOn = maxSampleDelta(crossfadeOut[(switchOn - 8)..<(switchOn + fadeLength + 16)])
            let crossfadeJumpOff = maxSampleDelta(crossfadeOut[(switchOff - 8)..<(switchOff + fadeLength + 16)])
            #expect(naiveJumpOn > 0.25)
            #expect(crossfadeJumpOn < naiveJumpOn * 0.2)
            #expect(crossfadeJumpOff < 0.06)
        }

        // 4. 48 kHz -> 44.1 kHz -> 48 kHz reconfiguration on the same AU instance
        do {
            let harness = try PitchShiftAUHarness(candidate: .newTimePitch, sampleRate: 48_000.0)
            let expectedHz = 440.0 * pow(2.0, 7.0 / 12.0)

            for rate in [48_000.0, 44_100.0, 48_000.0] {
                if rate != harness.sampleRate {
                    try harness.reconfigure(sampleRate: rate)
                }
                try harness.setPitch(semitones: 7)
                let frameCount = Int(rate)
                let signal = makeSineWave(frequencyHz: 440.0, amplitude: 0.5, sampleRate: rate, frameCount: frameCount)
                let result = harness.processStream(left: signal, right: signal, blockSizes: [512])
                #expect(result.errorCount == 0)

                let spec = analyzeSpectrum(result.left[(frameCount / 2)..<(frameCount / 2 + 16_384)], sampleRate: rate)
                #expect(abs(1200.0 * log2(spec.peakHz / expectedHz)) < 1.0)

                let reportedMs = harness.reportedLatencySeconds() * 1000.0
                let expectedMs = 4096.0 / rate * 1000.0
                #expect(abs(reportedMs - expectedMs) < 0.1)
            }
        }
    }
}

// MARK: - Real-Time-Safe Push->Pull Audio Unit Test Harness

private struct PitchShiftInputContext {
    var inputLeft: UnsafePointer<Float>?
    var inputRight: UnsafePointer<Float>?
    var availableFrames: UInt32 = 0
    var consumedFrames: UInt32 = 0
    var pullCallCount: UInt64 = 0
    var totalPulledFrames: UInt64 = 0
    var mismatchedPullCount: UInt64 = 0
    var underrunCount: UInt64 = 0
}

private let pitchShiftPullCallback: AURenderCallback = {
    inRefCon, _, _, _, inNumberFrames, ioData in
    let context = inRefCon.assumingMemoryBound(to: PitchShiftInputContext.self)
    context.pointee.pullCallCount &+= 1
    context.pointee.totalPulledFrames &+= UInt64(inNumberFrames)

    guard let ioData else {
        return kAudio_ParamError
    }
    let buffers = UnsafeMutableAudioBufferListPointer(ioData)
    guard buffers.count >= 2, let dstLeft = buffers[0].mData, let dstRight = buffers[1].mData else {
        return kAudio_ParamError
    }

    let requested = Int(inNumberFrames)
    let remaining = Int(context.pointee.availableFrames) - Int(context.pointee.consumedFrames)
    if remaining != requested {
        context.pointee.mismatchedPullCount &+= 1
    }

    let copyFrames = max(0, min(requested, remaining))
    if copyFrames < requested {
        context.pointee.underrunCount &+= 1
    }

    let floatSize = MemoryLayout<Float>.size
    let copyBytes = copyFrames * floatSize
    let zeroBytes = (requested - copyFrames) * floatSize
    let offset = Int(context.pointee.consumedFrames)

    if copyFrames > 0, let srcLeft = context.pointee.inputLeft, let srcRight = context.pointee.inputRight {
        memcpy(dstLeft, srcLeft.advanced(by: offset), copyBytes)
        memcpy(dstRight, srcRight.advanced(by: offset), copyBytes)
    }
    if zeroBytes > 0 {
        memset(dstLeft.advanced(by: copyBytes), 0, zeroBytes)
        memset(dstRight.advanced(by: copyBytes), 0, zeroBytes)
    }
    buffers[0].mDataByteSize = UInt32(requested * floatSize)
    buffers[1].mDataByteSize = UInt32(requested * floatSize)
    context.pointee.consumedFrames &+= UInt32(copyFrames)
    return noErr
}

private enum PitchShiftPoCError: Error {
    case componentNotFound
    case audioUnitFailure(operation: String, status: OSStatus)
}

private final class PitchShiftAUHarness {
    enum Candidate {
        case pitch
        case newTimePitch

        var componentType: OSType {
            switch self {
            case .pitch: return kAudioUnitType_Effect
            case .newTimePitch: return kAudioUnitType_FormatConverter
            }
        }

        var componentSubType: OSType {
            switch self {
            case .pitch: return kAudioUnitSubType_Pitch
            case .newTimePitch: return kAudioUnitSubType_NewTimePitch
            }
        }

        var pitchParameterID: AudioUnitParameterID {
            switch self {
            case .pitch: return kTimePitchParam_Pitch
            case .newTimePitch: return kNewTimePitchParam_Pitch
            }
        }
    }

    let candidate: Candidate
    private(set) var sampleRate: Double
    private let maxFrames: UInt32
    private let unit: AudioUnit
    private let inputContext: UnsafeMutablePointer<PitchShiftInputContext>
    private let outputListRaw: UnsafeMutableRawPointer
    private let outputListPointer: UnsafeMutablePointer<AudioBufferList>
    private var sampleTime: Double = 0

    var pullStats: PitchShiftInputContext {
        inputContext.pointee
    }

    init(candidate: Candidate, sampleRate: Double, maxFrames: UInt32 = 4096) throws {
        self.candidate = candidate
        self.sampleRate = sampleRate
        self.maxFrames = maxFrames

        inputContext = UnsafeMutablePointer<PitchShiftInputContext>.allocate(capacity: 1)
        inputContext.initialize(to: PitchShiftInputContext())

        let listByteSize = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.stride
        outputListRaw = UnsafeMutableRawPointer.allocate(
            byteCount: listByteSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        outputListPointer = outputListRaw.assumingMemoryBound(to: AudioBufferList.self)
        outputListPointer.pointee.mNumberBuffers = 2

        var description = AudioComponentDescription(
            componentType: candidate.componentType,
            componentSubType: candidate.componentSubType,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else {
            inputContext.deinitialize(count: 1)
            inputContext.deallocate()
            outputListRaw.deallocate()
            throw PitchShiftPoCError.componentNotFound
        }

        var instance: AudioUnit?
        let createStatus = AudioComponentInstanceNew(component, &instance)
        guard createStatus == noErr, let createdUnit = instance else {
            inputContext.deinitialize(count: 1)
            inputContext.deallocate()
            outputListRaw.deallocate()
            throw PitchShiftPoCError.audioUnitFailure(operation: "AudioComponentInstanceNew", status: createStatus)
        }
        self.unit = createdUnit

        do {
            try configureAndInitialize(sampleRate: sampleRate)
        } catch {
            AudioComponentInstanceDispose(createdUnit)
            inputContext.deinitialize(count: 1)
            inputContext.deallocate()
            outputListRaw.deallocate()
            throw error
        }
    }

    deinit {
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        inputContext.deinitialize(count: 1)
        inputContext.deallocate()
        outputListRaw.deallocate()
    }

    func reconfigure(sampleRate: Double) throws {
        let uninitStatus = AudioUnitUninitialize(unit)
        guard uninitStatus == noErr else {
            throw PitchShiftPoCError.audioUnitFailure(operation: "AudioUnitUninitialize", status: uninitStatus)
        }
        sampleTime = 0
        try configureAndInitialize(sampleRate: sampleRate)
    }

    func setPitch(semitones: Int) throws {
        if candidate == .newTimePitch {
            let rateStatus = AudioUnitSetParameter(unit, kNewTimePitchParam_Rate, kAudioUnitScope_Global, 0, 1.0, 0)
            guard rateStatus == noErr else {
                throw PitchShiftPoCError.audioUnitFailure(operation: "SetRate", status: rateStatus)
            }
        }
        let cents = Float(semitones * 100)
        let status = AudioUnitSetParameter(unit, candidate.pitchParameterID, kAudioUnitScope_Global, 0, cents, 0)
        guard status == noErr else {
            throw PitchShiftPoCError.audioUnitFailure(operation: "SetPitch", status: status)
        }
    }

    func reportedLatencySeconds() -> Double {
        var latency: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioUnitGetProperty(unit, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0, &latency, &size)
        return status == noErr ? latency : -1
    }

    func reset() -> OSStatus {
        sampleTime = 0
        return AudioUnitReset(unit, kAudioUnitScope_Global, 0)
    }

    func render(
        inputLeft: UnsafePointer<Float>,
        inputRight: UnsafePointer<Float>,
        outputLeft: UnsafeMutablePointer<Float>,
        outputRight: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) -> OSStatus {
        inputContext.pointee.inputLeft = inputLeft
        inputContext.pointee.inputRight = inputRight
        inputContext.pointee.availableFrames = UInt32(frameCount)
        inputContext.pointee.consumedFrames = 0

        let byteSize = UInt32(frameCount * MemoryLayout<Float>.size)
        let buffers = UnsafeMutableAudioBufferListPointer(outputListPointer)
        buffers[0] = AudioBuffer(
            mNumberChannels: 1, mDataByteSize: byteSize, mData: UnsafeMutableRawPointer(outputLeft))
        buffers[1] = AudioBuffer(
            mNumberChannels: 1, mDataByteSize: byteSize, mData: UnsafeMutableRawPointer(outputRight))

        var flags = AudioUnitRenderActionFlags()
        var timestamp = AudioTimeStamp()
        timestamp.mFlags = .sampleTimeValid
        timestamp.mSampleTime = sampleTime

        let status = AudioUnitRender(unit, &flags, &timestamp, 0, UInt32(frameCount), outputListPointer)
        sampleTime += Double(frameCount)
        return status
    }

    func processStream(left: [Float], right: [Float], blockSizes: [Int]) -> (
        left: [Float], right: [Float], errorCount: Int
    ) {
        let totalFrames = min(left.count, right.count)
        var outLeft = [Float](repeating: 0, count: totalFrames)
        var outRight = [Float](repeating: 0, count: totalFrames)
        var errorCount = 0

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
                        var offset = 0
                        var blockIndex = 0
                        while offset < totalFrames {
                            let count = min(blockSizes[blockIndex % blockSizes.count], totalFrames - offset)
                            let status = render(
                                inputLeft: inL.advanced(by: offset),
                                inputRight: inR.advanced(by: offset),
                                outputLeft: outL.advanced(by: offset),
                                outputRight: outR.advanced(by: offset),
                                frameCount: count
                            )
                            if status != noErr {
                                errorCount += 1
                            }
                            offset += count
                            blockIndex += 1
                        }
                    }
                }
            }
        }
        return (outLeft, outRight, errorCount)
    }

    private func configureAndInitialize(sampleRate: Double) throws {
        self.sampleRate = sampleRate
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)

        var status = AudioUnitSetProperty(
            unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &asbd, asbdSize)
        guard status == noErr else {
            throw PitchShiftPoCError.audioUnitFailure(operation: "SetInputStreamFormat", status: status)
        }
        status = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &asbd, asbdSize)
        guard status == noErr else {
            throw PitchShiftPoCError.audioUnitFailure(operation: "SetOutputStreamFormat", status: status)
        }

        var maxSlice = maxFrames
        status = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global,
            0,
            &maxSlice,
            UInt32(MemoryLayout<UInt32>.size)
        )
        guard status == noErr else {
            throw PitchShiftPoCError.audioUnitFailure(operation: "SetMaxFramesPerSlice", status: status)
        }

        var callback = AURenderCallbackStruct(
            inputProc: pitchShiftPullCallback,
            inputProcRefCon: UnsafeMutableRawPointer(inputContext)
        )
        status = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input,
            0,
            &callback,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard status == noErr else {
            throw PitchShiftPoCError.audioUnitFailure(operation: "SetRenderCallback", status: status)
        }

        status = AudioUnitInitialize(unit)
        guard status == noErr else {
            throw PitchShiftPoCError.audioUnitFailure(operation: "AudioUnitInitialize", status: status)
        }
    }
}

// MARK: - Synthetic Signal & Spectral Analysis Helpers

private func allFinite(_ samples: [Float]) -> Bool {
    samples.allSatisfy(\.isFinite)
}

private func makeSineWave(frequencyHz: Double, amplitude: Float, sampleRate: Double, frameCount: Int) -> [Float] {
    (0..<frameCount).map { frame in
        Float(Double(amplitude) * sin(2.0 * Double.pi * frequencyHz * Double(frame) / sampleRate))
    }
}

private func computeRMS(_ samples: ArraySlice<Float>) -> Double {
    guard !samples.isEmpty else { return 0 }
    var sum = 0.0
    for sample in samples {
        let value = Double(sample)
        sum += value * value
    }
    return sqrt(sum / Double(samples.count))
}

private func computeCorrelation(_ lhs: ArraySlice<Float>, _ rhs: ArraySlice<Float>) -> Double {
    var dot = 0.0
    var normL = 0.0
    var normR = 0.0
    for (left, right) in zip(lhs, rhs) {
        let lVal = Double(left)
        let rVal = Double(right)
        dot += lVal * rVal
        normL += lVal * lVal
        normR += rVal * rVal
    }
    let denom = sqrt(normL * normR)
    return denom > 1e-12 ? dot / denom : 0.0
}

private func maxSampleDelta(_ samples: ArraySlice<Float>) -> Float {
    guard samples.count >= 2 else { return 0 }
    var maximum: Float = 0
    var previous = samples[samples.startIndex]
    for sample in samples.dropFirst() {
        maximum = max(maximum, abs(sample - previous))
        previous = sample
    }
    return maximum
}

private func analyzeSpectrum(
    _ samples: ArraySlice<Float>,
    sampleRate: Double
) -> (peakHz: Double, magnitudes: [Double], binHz: Double) {
    let fftSize = 1 << Int(floor(log2(Double(samples.count))))
    let startIndex = samples.startIndex + (samples.count - fftSize) / 2
    var windowed = [Float](repeating: 0, count: fftSize)
    for index in 0..<fftSize {
        let weight = 0.5 * (1.0 - cos(2.0 * Double.pi * Double(index) / Double(fftSize)))
        windowed[index] = samples[startIndex + index] * Float(weight)
    }

    let log2n = vDSP_Length(fftSize.trailingZeroBitCount)
    let halfSize = fftSize / 2
    guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
        return (0, [Double](repeating: 0, count: halfSize), sampleRate / Double(fftSize))
    }
    defer { vDSP_destroy_fftsetup(setup) }

    var real = [Float](repeating: 0, count: halfSize)
    var imag = [Float](repeating: 0, count: halfSize)
    real.withUnsafeMutableBufferPointer { realPtr in
        imag.withUnsafeMutableBufferPointer { imagPtr in
            guard let realBase = realPtr.baseAddress, let imagBase = imagPtr.baseAddress else {
                return
            }
            var split = DSPSplitComplex(realp: realBase, imagp: imagBase)
            windowed.withUnsafeBufferPointer { windowPtr in
                guard let windowBase = windowPtr.baseAddress else {
                    return
                }
                windowBase.withMemoryRebound(to: DSPComplex.self, capacity: halfSize) { complexPtr in
                    vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(halfSize))
                }
            }
            vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
        }
    }

    var magnitudes = [Double](repeating: 0, count: halfSize)
    var maxBin = 1
    for bin in 1..<halfSize {
        magnitudes[bin] = hypot(Double(real[bin]), Double(imag[bin]))
        if magnitudes[bin] > magnitudes[maxBin] {
            maxBin = bin
        }
    }

    let refinedBin = parabolicPeakBin(magnitudes: magnitudes, centerBin: maxBin)
    let binHz = sampleRate / Double(fftSize)
    return (refinedBin * binHz, magnitudes, binHz)
}

private func parabolicPeakBin(magnitudes: [Double], centerBin: Int) -> Double {
    guard centerBin > 1, centerBin < magnitudes.count - 1 else {
        return Double(centerBin)
    }
    let y0 = log(max(1e-12, magnitudes[centerBin - 1]))
    let y1 = log(max(1e-12, magnitudes[centerBin]))
    let y2 = log(max(1e-12, magnitudes[centerBin + 1]))
    let denom = y0 - 2.0 * y1 + y2
    guard abs(denom) > 1e-12 else {
        return Double(centerBin)
    }
    return Double(centerBin) + 0.5 * (y0 - y2) / denom
}

private func findLocalPeakHz(
    magnitudes: [Double],
    binHz: Double,
    aroundHz: Double,
    halfWindowHz: Double
) -> Double {
    let center = Int((aroundHz / binHz).rounded())
    let halfBins = max(2, Int((halfWindowHz / binHz).rounded()))
    let lower = max(1, center - halfBins)
    let upper = min(magnitudes.count - 1, center + halfBins)
    var bestBin = lower
    for bin in lower...upper where magnitudes[bin] > magnitudes[bestBin] {
        bestBin = bin
    }
    return parabolicPeakBin(magnitudes: magnitudes, centerBin: bestBin) * binHz
}

private func localPeakMagnitude(
    magnitudes: [Double],
    binHz: Double,
    aroundHz: Double,
    halfWindowHz: Double
) -> Double {
    let center = Int((aroundHz / binHz).rounded())
    let halfBins = max(2, Int((halfWindowHz / binHz).rounded()))
    let lower = max(1, center - halfBins)
    let upper = min(magnitudes.count - 1, center + halfBins)
    return magnitudes[lower...upper].max() ?? 0.0
}

private func computeToneSNRDB(
    magnitudes: [Double],
    binHz: Double,
    targetFrequencies: [Double],
    halfBandwidthHz: Double = 35.0
) -> Double {
    var signalPower = 0.0
    var noisePower = 0.0
    for (bin, mag) in magnitudes.enumerated() where bin >= 2 {
        let freq = Double(bin) * binHz
        let power = mag * mag
        if targetFrequencies.contains(where: { abs(freq - $0) <= halfBandwidthHz }) {
            signalPower += power
        } else {
            noisePower += power
        }
    }
    guard noisePower > 1e-20 else {
        return 120.0
    }
    return 10.0 * log10(max(1e-20, signalPower) / noisePower)
}
