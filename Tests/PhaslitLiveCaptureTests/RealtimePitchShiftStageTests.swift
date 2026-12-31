import Accelerate
import AudioToolbox
import CPhaslitAtomics
import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitLocalization
import Testing

@testable import PhaslitLiveCapture

@Suite("RealtimePitchShiftStage Tests")
struct RealtimePitchShiftStageTests {
    @Test("Rejects invalid sample rates and maxFrames values")
    func validatesConstructionArguments() {
        for badRate in [0.0, -48_000.0, .nan, .infinity] {
            #expect(throws: RealtimePitchShiftError.self) {
                _ = try RealtimePitchShiftStage(sampleRate: badRate)
            }
        }
        for badMaxFrames in [0, -1, -512] {
            #expect(throws: RealtimePitchShiftError.self) {
                _ = try RealtimePitchShiftStage(sampleRate: 48_000, maxFrames: badMaxFrames)
            }
        }
    }

    @Test("Bypassed stage passes audio through bit-identically even with non-zero preserved semitones")
    func bypassedStageIsBitIdenticalAndZeroLatency() throws {
        let sampleRate = 48_000.0
        let frameCount = 4096
        let blockSize = 512
        let store = PitchShiftControlStore(initial: PitchTranspose(semitones: 5), isBypassed: true)
        let stage = try RealtimePitchShiftStage(sampleRate: sampleRate, initialControl: store.load())

        let inLeft = makeSineWave(frequencyHz: 440.0, amplitude: 0.6, sampleRate: sampleRate, frameCount: frameCount)
        let inRight = makeSineWave(frequencyHz: 660.0, amplitude: 0.4, sampleRate: sampleRate, frameCount: frameCount)

        // Out-of-place
        var outLeft = [Float](repeating: 0, count: frameCount)
        var outRight = [Float](repeating: 0, count: frameCount)
        processBlocks(
            stage: stage,
            store: store,
            inputLeft: inLeft,
            inputRight: inRight,
            outputLeft: &outLeft,
            outputRight: &outRight,
            blockSizes: [blockSize]
        )
        #expect(outLeft == inLeft)
        #expect(outRight == inRight)

        // In-place
        var inPlaceLeft = inLeft
        var inPlaceRight = inRight
        processBlocksInPlace(
            stage: stage,
            store: store,
            left: &inPlaceLeft,
            right: &inPlaceRight,
            blockSizes: [blockSize]
        )
        #expect(inPlaceLeft == inLeft)
        #expect(inPlaceRight == inRight)
    }

    @Test("Shifts frequency accurately across ±12 semitones, variable block sizes, and chunk sizes exceeding maxFrames")
    func shiftsFrequencyAcrossRangeAndBlockSizes() throws {
        let sampleRate = 48_000.0
        let totalFrames = 65_536
        let inputLeft = makeSineWave(
            frequencyHz: 440.0, amplitude: 0.5, sampleRate: sampleRate, frameCount: totalFrames)
        let inputRight = makeSineWave(
            frequencyHz: 713.0, amplitude: 0.5, sampleRate: sampleRate, frameCount: totalFrames)

        for semitones in [-12, -5, -1, 0, 1, 2, 7, 12] {
            let transpose = PitchTranspose(semitones: semitones)
            let store = PitchShiftControlStore(initial: transpose, isBypassed: false)
            let stage = try RealtimePitchShiftStage(
                sampleRate: sampleRate,
                maxFrames: 1024,
                initialControl: store.load()
            )
            var outLeft = [Float](repeating: 0, count: totalFrames)
            var outRight = [Float](repeating: 0, count: totalFrames)

            // Exercise variable block sizes including 1536 > maxFrames (1024)
            processBlocks(
                stage: stage,
                store: store,
                inputLeft: inputLeft,
                inputRight: inputRight,
                outputLeft: &outLeft,
                outputRight: &outRight,
                blockSizes: [128, 256, 512, 1536]
            )

            #expect(allFinite(outLeft))
            #expect(allFinite(outRight))

            let steady = 24_576..<(24_576 + 32_768)
            let specL = analyzeSpectrum(outLeft[steady], sampleRate: sampleRate)
            let specR = analyzeSpectrum(outRight[steady], sampleRate: sampleRate)
            let expectedL = 440.0 * transpose.frequencyRatio
            let expectedR = 713.0 * transpose.frequencyRatio
            let centsErrL = abs(1200.0 * log2(specL.peakHz / expectedL))
            let centsErrR = abs(1200.0 * log2(specR.peakHz / expectedR))

            #expect(centsErrL < 2.0)
            #expect(centsErrR < 2.0)
            if semitones == 0 {
                // Active 0-semitone processing runs through NewTimePitch (not zero-latency dry bypass).
                #expect(outLeft != inputLeft)
                #expect(outRight != inputRight)
            }
        }
    }

    @Test("Bypass toggling, mid-fade reversal, live stepping, and requestReset avoid clicks and clear delay tail")
    func bypassCrossfadeResetAndLiveStepping() throws {
        let sampleRate = 48_000.0
        let blockSize = 512

        // 1. OFF -> ON (+2) -> OFF bypass transition with 5 ms raised-cosine crossfade
        do {
            let totalFrames = 72_000
            let switchOnFrame = 24_064
            let switchOffFrame = 48_128
            let cosine = (0..<totalFrames).map {
                Float(0.5 * cos(2.0 * Double.pi * 440.0 * Double($0) / sampleRate))
            }
            let store = PitchShiftControlStore(initial: PitchTranspose(semitones: 2), isBypassed: true)
            let stage = try RealtimePitchShiftStage(sampleRate: sampleRate, initialControl: store.load())
            var outLeft = [Float](repeating: 0, count: totalFrames)
            var outRight = [Float](repeating: 0, count: totalFrames)

            cosine.withUnsafeBufferPointer { inPtr in
                outLeft.withUnsafeMutableBufferPointer { outLPtr in
                    outRight.withUnsafeMutableBufferPointer { outRPtr in
                        guard let inBase = inPtr.baseAddress,
                            let outLBase = outLPtr.baseAddress,
                            let outRBase = outRPtr.baseAddress
                        else {
                            return
                        }
                        for offset in stride(from: 0, to: totalFrames, by: blockSize) {
                            if offset == switchOnFrame {
                                store.setBypassed(false)
                            } else if offset == switchOffFrame {
                                store.setBypassed(true)
                            }
                            let count = min(blockSize, totalFrames - offset)
                            stage.process(
                                inputLeft: inBase.advanced(by: offset),
                                inputRight: inBase.advanced(by: offset),
                                outputLeft: outLBase.advanced(by: offset),
                                outputRight: outRBase.advanced(by: offset),
                                frameCount: count,
                                controlPointer: UnsafePointer(store.pointer)
                            )
                        }
                    }
                }
            }

            let fadeFrames = stage.crossfadeFrameCount
            let jumpOn = maxSampleDelta(outLeft[(switchOnFrame - 8)..<(switchOnFrame + fadeFrames + 16)])
            let jumpOff = maxSampleDelta(outLeft[(switchOffFrame - 8)..<(switchOffFrame + fadeFrames + 16)])
            #expect(jumpOn < 0.06)
            #expect(jumpOff < 0.06)

            // After fadeout completes, stage returns to bit-identical dry passthrough.
            let dryTailStart = switchOffFrame + fadeFrames + blockSize
            #expect(Array(outLeft[dryTailStart..<totalFrames]) == Array(cosine[dryTailStart..<totalFrames]))
        }

        // 2. Mid-fade reversal (OFF -> ON -> immediately back to OFF inside 5 ms fade) stays smooth and finite
        do {
            let totalFrames = 16_384
            let tinyBlock = 64
            let cosine = (0..<totalFrames).map {
                Float(0.5 * cos(2.0 * Double.pi * 440.0 * Double($0) / sampleRate))
            }
            let store = PitchShiftControlStore(initial: PitchTranspose(semitones: 2), isBypassed: true)
            let stage = try RealtimePitchShiftStage(sampleRate: sampleRate, initialControl: store.load())
            var outLeft = [Float](repeating: 0, count: totalFrames)
            var outRight = [Float](repeating: 0, count: totalFrames)

            cosine.withUnsafeBufferPointer { inPtr in
                outLeft.withUnsafeMutableBufferPointer { outLPtr in
                    outRight.withUnsafeMutableBufferPointer { outRPtr in
                        guard let inBase = inPtr.baseAddress,
                            let outLBase = outLPtr.baseAddress,
                            let outRBase = outRPtr.baseAddress
                        else {
                            return
                        }
                        for offset in stride(from: 0, to: totalFrames, by: tinyBlock) {
                            if offset == 4096 {
                                store.setBypassed(false)
                            } else if offset == 4096 + 128 {
                                // Reverse while still ~halfway through the 240-sample fade-in
                                store.setBypassed(true)
                            }
                            let count = min(tinyBlock, totalFrames - offset)
                            stage.process(
                                inputLeft: inBase.advanced(by: offset),
                                inputRight: inBase.advanced(by: offset),
                                outputLeft: outLBase.advanced(by: offset),
                                outputRight: outRBase.advanced(by: offset),
                                frameCount: count,
                                controlPointer: UnsafePointer(store.pointer)
                            )
                        }
                    }
                }
            }

            #expect(allFinite(outLeft))
            #expect(maxSampleDelta(outLeft[3072..<8192]) < 0.06)
            #expect(Array(outLeft[8192..<totalFrames]) == Array(cosine[8192..<totalFrames]))
        }

        // 3. Live stepping across 0 semitones (+1 -> 0 -> -1 -> +2 -> -3 -> +7) while enabled without clicks or bypass
        do {
            let phaseFrames = 16_384
            let steps = [1, 0, -1, 2, -3, 7]
            let totalFrames = phaseFrames * steps.count
            let cosine = (0..<totalFrames).map {
                Float(0.5 * cos(2.0 * Double.pi * 440.0 * Double($0) / sampleRate))
            }
            let store = PitchShiftControlStore(initial: PitchTranspose(semitones: steps[0]), isBypassed: false)
            let stage = try RealtimePitchShiftStage(sampleRate: sampleRate, initialControl: store.load())
            var outLeft = [Float](repeating: 0, count: totalFrames)
            var outRight = [Float](repeating: 0, count: totalFrames)

            cosine.withUnsafeBufferPointer { inPtr in
                outLeft.withUnsafeMutableBufferPointer { outLPtr in
                    outRight.withUnsafeMutableBufferPointer { outRPtr in
                        guard let inBase = inPtr.baseAddress,
                            let outLBase = outLPtr.baseAddress,
                            let outRBase = outRPtr.baseAddress
                        else {
                            return
                        }
                        for offset in stride(from: 0, to: totalFrames, by: blockSize) {
                            let stepIndex = offset / phaseFrames
                            if offset % phaseFrames == 0 {
                                store.store(PitchTranspose(semitones: steps[stepIndex]))
                            }
                            let count = min(blockSize, totalFrames - offset)
                            stage.process(
                                inputLeft: inBase.advanced(by: offset),
                                inputRight: inBase.advanced(by: offset),
                                outputLeft: outLBase.advanced(by: offset),
                                outputRight: outRBase.advanced(by: offset),
                                frameCount: count,
                                controlPointer: UnsafePointer(store.pointer)
                            )
                        }
                    }
                }
            }

            #expect(allFinite(outLeft))
            #expect(maxSampleDelta(outLeft[8192..<totalFrames]) < 0.1)

            // Verify 0-semitone phase (step index 1) stays active through NewTimePitch without AU reset dropout.
            let zeroPhaseStart = phaseFrames
            let zeroTransitionWindow = zeroPhaseStart..<(zeroPhaseStart + 2048)
            var transitionEnergy: Double = 0
            for index in zeroTransitionWindow {
                let sample = Double(outLeft[index])
                transitionEnergy += sample * sample
            }
            let transitionRMS = sqrt(transitionEnergy / Double(zeroTransitionWindow.count))
            #expect(transitionRMS > 0.15)
            let zeroSlice = zeroPhaseStart..<(zeroPhaseStart + 4096)
            #expect(Array(outLeft[zeroSlice]) != Array(cosine[zeroSlice]))

            let zeroSteady = (zeroPhaseStart + 4096)..<(zeroPhaseStart + 12_288)
            let zeroSpec = analyzeSpectrum(outLeft[zeroSteady], sampleRate: sampleRate)
            #expect(abs(1200.0 * log2(zeroSpec.peakHz / 440.0)) < 2.0)
        }

        // 3b. Updating semitones while OFF preserves bypass, then enabling applies the preserved semitones.
        do {
            let totalFrames = 48_000
            let input = makeSineWave(
                frequencyHz: 440.0,
                amplitude: 0.5,
                sampleRate: sampleRate,
                frameCount: totalFrames
            )
            let store = PitchShiftControlStore(initial: .zero, isBypassed: true)
            let stage = try RealtimePitchShiftStage(sampleRate: sampleRate, initialControl: store.load())
            var outLeft = [Float](repeating: 0, count: totalFrames)
            var outRight = [Float](repeating: 0, count: totalFrames)

            // Change semitones while OFF -> first 8192 frames stay bit-identical bypass.
            store.store(PitchTranspose(semitones: -3))
            input.withUnsafeBufferPointer { inPtr in
                outLeft.withUnsafeMutableBufferPointer { outLPtr in
                    outRight.withUnsafeMutableBufferPointer { outRPtr in
                        guard let inBase = inPtr.baseAddress,
                            let outLBase = outLPtr.baseAddress,
                            let outRBase = outRPtr.baseAddress
                        else {
                            return
                        }
                        for offset in stride(from: 0, to: totalFrames, by: blockSize) {
                            if offset == 8192 {
                                store.setBypassed(false)
                            }
                            let count = min(blockSize, totalFrames - offset)
                            stage.process(
                                inputLeft: inBase.advanced(by: offset),
                                inputRight: inBase.advanced(by: offset),
                                outputLeft: outLBase.advanced(by: offset),
                                outputRight: outRBase.advanced(by: offset),
                                frameCount: count,
                                controlPointer: UnsafePointer(store.pointer)
                            )
                        }
                    }
                }
            }

            #expect(Array(outLeft[0..<8192]) == Array(input[0..<8192]))
            let enabledSteady = 24_576..<(24_576 + 16_384)
            let enabledSpec = analyzeSpectrum(outLeft[enabledSteady], sampleRate: sampleRate)
            let expectedHz = 440.0 * PitchTranspose(semitones: -3).frequencyRatio
            #expect(abs(1200.0 * log2(enabledSpec.peakHz / expectedHz)) < 2.0)
        }

        // 4. requestReset() clears AU delay tail completely
        do {
            let store = PitchShiftControlStore(initial: PitchTranspose(semitones: 5), isBypassed: false)
            let stage = try RealtimePitchShiftStage(sampleRate: sampleRate, initialControl: store.load())
            let loud = makeSineWave(frequencyHz: 440.0, amplitude: 0.8, sampleRate: sampleRate, frameCount: 16_384)
            var outL = [Float](repeating: 0, count: 16_384)
            var outR = [Float](repeating: 0, count: 16_384)
            processBlocks(
                stage: stage,
                store: store,
                inputLeft: loud,
                inputRight: loud,
                outputLeft: &outL,
                outputRight: &outR,
                blockSizes: [blockSize]
            )

            store.requestReset()
            let silence = [Float](repeating: 0, count: 8192)
            var afterResetL = [Float](repeating: 1, count: 8192)
            var afterResetR = [Float](repeating: 1, count: 8192)
            processBlocks(
                stage: stage,
                store: store,
                inputLeft: silence,
                inputRight: silence,
                outputLeft: &afterResetL,
                outputRight: &afterResetR,
                blockSizes: [blockSize]
            )

            let peak = afterResetL.map(abs).max() ?? 1.0
            #expect(peak == 0.0)
        }
    }

    @Test("AudioBufferRouter.routeWithPipeline integrates post-STFT spatial isolation and pitch shifting")
    func audioBufferRouterPostSTFTIntegration() throws {
        let sampleRate = 48_000.0
        let totalFrames = 65_536
        let blockSize = 512
        let leftFreq = 468.75
        let centerFreq = 1_125.0
        let rightFreq = 1_687.5

        var interleavedIn = [Float](repeating: 0, count: totalFrames * 2)
        let centerGain = Float(1.0 / sqrt(2.0))
        for frame in 0..<totalFrames {
            let t = Double(frame) / sampleRate
            let hardL = Float(0.35 * sin(2.0 * Double.pi * leftFreq * t))
            let center = Float(0.35 * sin(2.0 * Double.pi * centerFreq * t))
            let hardR = Float(0.35 * sin(2.0 * Double.pi * rightFreq * t))
            interleavedIn[frame * 2] = hardL + center * centerGain
            interleavedIn[frame * 2 + 1] = hardR + center * centerGain
        }

        let layout = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 2
        )

        func run(
            parameters: SpatialParameters,
            semitones: Int,
            isBypassed: Bool = false
        ) throws -> (left: [Float], right: [Float]) {
            let paramStore = SpatialParameterStore(initial: parameters)
            let processor = SpatialIsolationProcessor(parameterStore: paramStore, smoothingFactor: 0.5)
            let pipeline = try StereoSTFTPipeline(
                configuration: DSPConfiguration(fftSize: 2048, hopSize: 512),
                sampleRate: sampleRate,
                spectralProcessor: processor
            )
            let scratch = StereoRenderScratch(capacity: 4096)
            let pitchStore = PitchShiftControlStore(
                initial: PitchTranspose(semitones: semitones),
                isBypassed: isBypassed
            )
            let pitchStage = try RealtimePitchShiftStage(
                sampleRate: sampleRate,
                maxFrames: scratch.capacity,
                initialControl: pitchStore.load()
            )

            var outLeft: [Float] = []
            var outRight: [Float] = []
            outLeft.reserveCapacity(totalFrames)
            outRight.reserveCapacity(totalFrames)

            for startFrame in stride(from: 0, to: totalFrames, by: blockSize) {
                let count = min(blockSize, totalFrames - startFrame)
                let inChunk = Array(interleavedIn[(startFrame * 2)..<((startFrame + count) * 2)])
                let outInit = [Float](repeating: 0, count: count * 2)
                withAudioBufferList(buffers: [(channels: 2, samples: inChunk)]) { inputList in
                    withMutableAudioBufferList(buffers: [(channels: 2, samples: outInit)]) { outputList, extract in
                        AudioBufferRouter.routeWithPipeline(
                            input: inputList,
                            output: outputList,
                            layout: layout,
                            pipeline: pipeline,
                            scratch: scratch,
                            pitchShiftStage: pitchStage,
                            pitchShiftControl: UnsafePointer(pitchStore.pointer)
                        )
                        let routed = extract()[0]
                        for frame in 0..<count {
                            outLeft.append(routed[frame * 2])
                            outRight.append(routed[frame * 2 + 1])
                        }
                    }
                }
            }
            return (outLeft, outRight)
        }

        let steady = 24_576..<(24_576 + 32_768)

        // Isolate Center + +2 semitones
        let centerShifted = try run(
            parameters: SpatialParameters(pan: 0.0, width: 0.25, mode: .isolate, depth: 1.0),
            semitones: 2
        )
        let centerSpec = analyzeSpectrum(centerShifted.left[steady], sampleRate: sampleRate)
        let expectedCenter = centerFreq * pow(2.0, 2.0 / 12.0)
        #expect(abs(1200.0 * log2(centerSpec.peakHz / expectedCenter)) < 2.0)
        #expect(computeCorrelation(centerShifted.left[steady], centerShifted.right[steady]) > 0.99)

        // Isolate Hard-Left + -2 semitones
        let leftShifted = try run(
            parameters: SpatialParameters(pan: -1.0, width: 0.25, mode: .isolate, depth: 1.0),
            semitones: -2
        )
        let leftSpec = analyzeSpectrum(leftShifted.left[steady], sampleRate: sampleRate)
        let expectedLeft = leftFreq * pow(2.0, -2.0 / 12.0)
        let leftSepDB =
            20.0
            * log10(
                max(1e-12, computeRMS(leftShifted.left[steady])) / max(1e-12, computeRMS(leftShifted.right[steady])))
        #expect(abs(1200.0 * log2(leftSpec.peakHz / expectedLeft)) < 2.0)
        #expect(leftSepDB > 20.0)

        // Bypassed preserves unshifted center frequency
        let bypassed = try run(
            parameters: SpatialParameters(pan: 0.0, width: 0.25, mode: .isolate, depth: 1.0),
            semitones: 0,
            isBypassed: true
        )
        let bypassSpec = analyzeSpectrum(bypassed.left[steady], sampleRate: sampleRate)
        #expect(abs(1200.0 * log2(bypassSpec.peakHz / centerFreq)) < 2.0)
    }

    @Test(
        "CoreAudioPassthroughBackend preserves transpose state and updates lookahead latency across sample-rate reinitialization"
    )
    func backendPreservesTransposeStateAcrossSampleRateReinitialization() throws {
        let store = PitchShiftControlStore()
        let backend = CoreAudioPassthroughBackend(
            dspConfiguration: DSPConfiguration(),
            pitchShiftControlStore: store
        )

        backend.setPitchTranspose(PitchTranspose(semitones: 7))
        backend.setPitchTransposeEnabled(true)
        #expect(backend.pitchTranspose == PitchTranspose(semitones: 7))
        #expect(backend.isPitchTransposeEnabled == true)

        // Session 1 at 48 kHz
        let stage48k = try backend.makePitchShiftStage(sampleRate: 48_000)
        let latency48kMs = stage48k.configuredLatencySeconds * 1000.0
        #expect(abs(latency48kMs - (4096.0 / 48_000.0 * 1000.0)) < 1.0)

        let total48k = 48_000
        let in48k = makeSineWave(frequencyHz: 440.0, amplitude: 0.5, sampleRate: 48_000, frameCount: total48k)
        var out48kL = [Float](repeating: 0, count: total48k)
        var out48kR = [Float](repeating: 0, count: total48k)
        processBlocks(
            stage: stage48k,
            store: store,
            inputLeft: in48k,
            inputRight: in48k,
            outputLeft: &out48kL,
            outputRight: &out48kR,
            blockSizes: [512]
        )
        let expectedHz = 440.0 * pow(2.0, 7.0 / 12.0)
        let spec48k = analyzeSpectrum(out48kL[24_000..<(24_000 + 16_384)], sampleRate: 48_000)
        #expect(abs(1200.0 * log2(spec48k.peakHz / expectedHz)) < 1.5)

        // Simulated reinitialization at 44.1 kHz
        let stage44k = try backend.makePitchShiftStage(sampleRate: 44_100)
        let latency44kMs = stage44k.configuredLatencySeconds * 1000.0
        #expect(abs(latency44kMs - (4096.0 / 44_100.0 * 1000.0)) < 1.0)

        let total44k = 44_100
        let in44k = makeSineWave(frequencyHz: 440.0, amplitude: 0.5, sampleRate: 44_100, frameCount: total44k)
        var out44kL = [Float](repeating: 0, count: total44k)
        var out44kR = [Float](repeating: 0, count: total44k)
        processBlocks(
            stage: stage44k,
            store: store,
            inputLeft: in44k,
            inputRight: in44k,
            outputLeft: &out44kL,
            outputRight: &out44kR,
            blockSizes: [512]
        )
        let spec44k = analyzeSpectrum(out44kL[22_050..<(22_050 + 16_384)], sampleRate: 44_100)
        #expect(abs(1200.0 * log2(spec44k.peakHz / expectedHz)) < 1.5)
    }

    @Test("Handles mid-fadeout reversal, multi-chunk fadeout completion, bypassed reset, and zero-frame calls")
    func midFadeoutReversalMultiChunkAndBypassEdgeCases() throws {
        let sampleRate = 48_000.0

        // 1. Mid-fadeout reversal (ON -> OFF -> back to ON inside 5 ms fadeout) stays click-free and active.
        do {
            let totalFrames = 32_768
            let tinyBlock = 64
            let switchOffFrame = 24_064
            let cosine = (0..<totalFrames).map {
                Float(0.5 * cos(2.0 * Double.pi * 440.0 * Double($0) / sampleRate))
            }
            let store = PitchShiftControlStore(initial: PitchTranspose(semitones: 2), isBypassed: false)
            let stage = try RealtimePitchShiftStage(sampleRate: sampleRate, initialControl: store.load())
            var outLeft = [Float](repeating: 0, count: totalFrames)
            var outRight = [Float](repeating: 0, count: totalFrames)

            cosine.withUnsafeBufferPointer { inPtr in
                outLeft.withUnsafeMutableBufferPointer { outLPtr in
                    outRight.withUnsafeMutableBufferPointer { outRPtr in
                        guard let inBase = inPtr.baseAddress,
                            let outLBase = outLPtr.baseAddress,
                            let outRBase = outRPtr.baseAddress
                        else {
                            return
                        }
                        for offset in stride(from: 0, to: totalFrames, by: tinyBlock) {
                            if offset == switchOffFrame {
                                store.setBypassed(true)
                            } else if offset == switchOffFrame + 128 {
                                // Reverse back to active halfway through the fadeout.
                                store.setBypassed(false)
                            }
                            let count = min(tinyBlock, totalFrames - offset)
                            stage.process(
                                inputLeft: inBase.advanced(by: offset),
                                inputRight: inBase.advanced(by: offset),
                                outputLeft: outLBase.advanced(by: offset),
                                outputRight: outRBase.advanced(by: offset),
                                frameCount: count,
                                controlPointer: UnsafePointer(store.pointer)
                            )
                        }
                    }
                }
            }
            #expect(allFinite(outLeft))
            #expect(maxSampleDelta(outLeft[(switchOffFrame - 64)..<(switchOffFrame + 1024)]) < 0.08)
        }

        // 2. Multi-chunk call (frameCount > maxFrames) where chunk 1 finishes fadeout and chunk 2 runs dry tail.
        do {
            let store = PitchShiftControlStore(initial: PitchTranspose(semitones: 3), isBypassed: false)
            let stage = try RealtimePitchShiftStage(
                sampleRate: sampleRate,
                maxFrames: 256,
                initialControl: store.load()
            )
            let input = makeSineWave(frequencyHz: 440.0, amplitude: 0.5, sampleRate: sampleRate, frameCount: 768)
            var outL = [Float](repeating: 0, count: 768)
            var outR = [Float](repeating: 0, count: 768)

            // Prime AU briefly, then request bypass and process 768 frames (> maxFrames 256) in one call.
            store.setBypassed(true)
            input.withUnsafeBufferPointer { inPtr in
                outL.withUnsafeMutableBufferPointer { outLPtr in
                    outR.withUnsafeMutableBufferPointer { outRPtr in
                        guard let inBase = inPtr.baseAddress,
                            let outLBase = outLPtr.baseAddress,
                            let outRBase = outRPtr.baseAddress
                        else {
                            return
                        }
                        stage.process(
                            inputLeft: inBase,
                            inputRight: inBase,
                            outputLeft: outLBase,
                            outputRight: outRBase,
                            frameCount: 768,
                            controlPointer: UnsafePointer(store.pointer)
                        )
                        // Zero-frame call is a safe no-op.
                        stage.process(
                            inputLeft: inBase,
                            inputRight: inBase,
                            outputLeft: outLBase,
                            outputRight: outRBase,
                            frameCount: 0,
                            controlPointer: UnsafePointer(store.pointer)
                        )
                    }
                }
            }
            // Trailing chunk (512..<768) must be bit-identical dry passthrough.
            #expect(Array(outL[512..<768]) == Array(input[512..<768]))
            #expect(Array(outR[512..<768]) == Array(input[512..<768]))

            // Bypassed requestReset() + bypassed transpose re-store keeps bit-identical passthrough.
            store.requestReset()
            store.store(.zero)
            var afterResetL = [Float](repeating: 0, count: 128)
            var afterResetR = [Float](repeating: 0, count: 128)
            processBlocks(
                stage: stage,
                store: store,
                inputLeft: Array(input[0..<128]),
                inputRight: Array(input[0..<128]),
                outputLeft: &afterResetL,
                outputRight: &afterResetR,
                blockSizes: [128]
            )
            #expect(afterResetL == Array(input[0..<128]))
        }
    }

    @Test("pitchShiftRenderInputCallback validates buffers and zero-pads underruns")
    func renderInputCallbackValidationAndUnderrunPadding() {
        var context = PitchShiftPullContext()
        var flags = AudioUnitRenderActionFlags()
        var timestamp = AudioTimeStamp()

        // 1. nil ioData -> kAudio_ParamError
        let nilStatus = withUnsafeMutablePointer(to: &context) { ctxPtr in
            pitchShiftRenderInputCallback(ctxPtr, &flags, &timestamp, 0, 4, nil)
        }
        #expect(nilStatus == kAudio_ParamError)

        // 2. Single-buffer ioData (< 2 stereo planar buffers) -> kAudio_ParamError
        withMutableAudioBufferList(buffers: [(channels: 1, samples: [Float](repeating: 0, count: 4))]) { list, _ in
            let status = withUnsafeMutablePointer(to: &context) { ctxPtr in
                pitchShiftRenderInputCallback(ctxPtr, &flags, &timestamp, 0, 4, list)
            }
            #expect(status == kAudio_ParamError)
        }

        // 3. Underrun (requested 6 frames with only 2 available) copies 2 frames and zero-pads 4 frames.
        let srcL: [Float] = [0.25, -0.5]
        let srcR: [Float] = [0.75, -0.25]
        srcL.withUnsafeBufferPointer { lPtr in
            srcR.withUnsafeBufferPointer { rPtr in
                context.inputLeft = lPtr.baseAddress
                context.inputRight = rPtr.baseAddress
                context.availableFrames = 2
                context.consumedFrames = 0

                let dstInit = [Float](repeating: 9.0, count: 6)
                withMutableAudioBufferList(
                    buffers: [(channels: 1, samples: dstInit), (channels: 1, samples: dstInit)]
                ) { list, extract in
                    let status = withUnsafeMutablePointer(to: &context) { ctxPtr in
                        pitchShiftRenderInputCallback(ctxPtr, &flags, &timestamp, 0, 6, list)
                    }
                    #expect(status == noErr)
                    let results = extract()
                    #expect(results[0] == [0.25, -0.5, 0.0, 0.0, 0.0, 0.0])
                    #expect(results[1] == [0.75, -0.25, 0.0, 0.0, 0.0, 0.0])
                    #expect(context.consumedFrames == 2)
                }
            }
        }
    }

    @Test("Shifts polyphonic chords accurately and preserves stereo separation, panning, and center coherence")
    func polyphonicChordStereoSeparationAndPanning() throws {
        let sampleRate = 48_000.0
        let totalFrames = 65_536
        let steady = 24_576..<(24_576 + 32_768)

        // Polyphonic A-major triad (220 Hz, 277.18 Hz, 329.63 Hz)
        let baseFreqs = [220.0, 220.0 * pow(2.0, 4.0 / 12.0), 220.0 * pow(2.0, 7.0 / 12.0)]
        let chord = (0..<totalFrames).map { index -> Float in
            let t = Double(index) / sampleRate
            let sum = baseFreqs.reduce(0.0) { $0 + sin(2.0 * Double.pi * $1 * t) }
            return Float(0.25 * sum)
        }

        for semitones in [-12, -2, 2, 12] {
            let store = PitchShiftControlStore(initial: PitchTranspose(semitones: semitones), isBypassed: false)
            let stage = try RealtimePitchShiftStage(sampleRate: sampleRate, initialControl: store.load())
            var outLeft = [Float](repeating: 0, count: totalFrames)
            var outRight = [Float](repeating: 0, count: totalFrames)
            processBlocks(
                stage: stage,
                store: store,
                inputLeft: chord,
                inputRight: chord,
                outputLeft: &outLeft,
                outputRight: &outRight,
                blockSizes: [512]
            )
            #expect(allFinite(outLeft))
            #expect(allFinite(outRight))

            let spectrum = analyzeSpectrum(outLeft[steady], sampleRate: sampleRate)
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

        // Stereo separation, intermediate constant-power panning (-0.5), and center coherence
        let sine440 = makeSineWave(frequencyHz: 440.0, amplitude: 0.5, sampleRate: sampleRate, frameCount: totalFrames)
        let silence = [Float](repeating: 0, count: totalFrames)
        let panL = Float(cos(Double.pi / 8.0))
        let panR = Float(sin(Double.pi / 8.0))
        let expectedPanDB = 20.0 * log10(Double(panL) / Double(panR))
        let pannedLeft = sine440.map { $0 * panL }
        let pannedRight = sine440.map { $0 * panR }

        for semitones in [-12, -2, 0, 2, 12] {
            let store = PitchShiftControlStore(initial: PitchTranspose(semitones: semitones), isBypassed: false)

            // Hard-left only -> zero crosstalk into right channel
            let hardLeftStage = try RealtimePitchShiftStage(sampleRate: sampleRate, initialControl: store.load())
            var hardLeftOutL = [Float](repeating: 0, count: totalFrames)
            var hardLeftOutR = [Float](repeating: 0, count: totalFrames)
            processBlocks(
                stage: hardLeftStage,
                store: store,
                inputLeft: sine440,
                inputRight: silence,
                outputLeft: &hardLeftOutL,
                outputRight: &hardLeftOutR,
                blockSizes: [512]
            )
            let hardSepDB =
                20.0
                * log10(
                    max(1e-12, computeRMS(hardLeftOutL[steady])) / max(1e-12, computeRMS(hardLeftOutR[steady]))
                )
            #expect(hardSepDB > 80.0)

            // Intermediate pan (-0.5)
            let panStage = try RealtimePitchShiftStage(sampleRate: sampleRate, initialControl: store.load())
            var panOutL = [Float](repeating: 0, count: totalFrames)
            var panOutR = [Float](repeating: 0, count: totalFrames)
            processBlocks(
                stage: panStage,
                store: store,
                inputLeft: pannedLeft,
                inputRight: pannedRight,
                outputLeft: &panOutL,
                outputRight: &panOutR,
                blockSizes: [512]
            )
            let panRatioDB =
                20.0
                * log10(
                    max(1e-12, computeRMS(panOutL[steady])) / max(1e-12, computeRMS(panOutR[steady]))
                )
            #expect(abs(panRatioDB - expectedPanDB) < 0.5)

            // Center (L == R) coherence
            let centerStage = try RealtimePitchShiftStage(sampleRate: sampleRate, initialControl: store.load())
            var centerOutL = [Float](repeating: 0, count: totalFrames)
            var centerOutR = [Float](repeating: 0, count: totalFrames)
            processBlocks(
                stage: centerStage,
                store: store,
                inputLeft: sine440,
                inputRight: sine440,
                outputLeft: &centerOutL,
                outputRight: &centerOutR,
                blockSizes: [512]
            )
            #expect(computeCorrelation(centerOutL[steady], centerOutR[steady]) > 0.999)
        }
    }

    @Test("Configured latency aligns with impulse response and stays under 100 ms")
    func configuredLatencyAlignsWithImpulseResponse() throws {
        for sampleRate in [44_100.0, 48_000.0] {
            for semitones in [0, -12, 2, 12] {
                let store = PitchShiftControlStore(initial: PitchTranspose(semitones: semitones), isBypassed: false)
                let stage = try RealtimePitchShiftStage(sampleRate: sampleRate, initialControl: store.load())

                let reportedLatencyMs = stage.configuredLatencySeconds * 1000.0
                #expect(reportedLatencyMs > 0.0)
                #expect(reportedLatencyMs < 100.0)

                let impulseIndex = 4096
                var impulse = [Float](repeating: 0, count: 20_480)
                impulse[impulseIndex] = 1.0
                var outLeft = [Float](repeating: 0, count: impulse.count)
                var outRight = [Float](repeating: 0, count: impulse.count)
                processBlocks(
                    stage: stage,
                    store: store,
                    inputLeft: impulse,
                    inputRight: impulse,
                    outputLeft: &outLeft,
                    outputRight: &outRight,
                    blockSizes: [512]
                )

                var peakIndex = impulseIndex
                var peakAmplitude: Float = 0
                for index in impulseIndex..<outLeft.count {
                    let magnitude = abs(outLeft[index])
                    if magnitude > peakAmplitude {
                        peakAmplitude = magnitude
                        peakIndex = index
                    }
                }
                let measuredLatencyMs = Double(peakIndex - impulseIndex) / sampleRate * 1000.0
                #expect(measuredLatencyMs < 100.0)
                #expect(abs(measuredLatencyMs - reportedLatencyMs) < 2.0)
            }
        }
    }

    @Test("RealtimePitchShiftError provides localized descriptions and recovery suggestions for all cases")
    func errorDescriptionsAndSuggestions() throws {
        let casesWithExpectedTokens: [(RealtimePitchShiftError, [String])] = [
            (.invalidSampleRate(0), ["0.0"]),
            (.invalidMaxFrames(-1), ["-1"]),
            (.audioUnitComponentNotFound, ["NewTimePitch"]),
            (.audioUnitFailure(operation: "AudioUnitInitialize", status: -50), ["AudioUnitInitialize", "-50"]),
        ]
        for language in [PhaslitLanguage.en, .ja] {
            try PhaslitL10n.withLanguage(language) {
                var seenDescriptions: Set<String> = []
                for (error, expectedTokens) in casesWithExpectedTokens {
                    let description = try #require(error.errorDescription)
                    #expect(!description.isEmpty)
                    #expect(error.recoverySuggestion?.isEmpty == false)
                    for token in expectedTokens {
                        #expect(
                            description.contains(token),
                            "Expected '\(token)' in '\(description)' [\(language.rawValue)]"
                        )
                    }
                    seenDescriptions.insert(description)
                }
                #expect(seenDescriptions.count == casesWithExpectedTokens.count)
            }
        }
    }
}

// MARK: - Helpers

private func processBlocks(
    stage: RealtimePitchShiftStage,
    store: PitchShiftControlStore,
    inputLeft: [Float],
    inputRight: [Float],
    outputLeft: inout [Float],
    outputRight: inout [Float],
    blockSizes: [Int]
) {
    let totalFrames = min(inputLeft.count, inputRight.count)
    inputLeft.withUnsafeBufferPointer { inLPtr in
        inputRight.withUnsafeBufferPointer { inRPtr in
            outputLeft.withUnsafeMutableBufferPointer { outLPtr in
                outputRight.withUnsafeMutableBufferPointer { outRPtr in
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
                        stage.process(
                            inputLeft: inL.advanced(by: offset),
                            inputRight: inR.advanced(by: offset),
                            outputLeft: outL.advanced(by: offset),
                            outputRight: outR.advanced(by: offset),
                            frameCount: count,
                            controlPointer: UnsafePointer(store.pointer)
                        )
                        offset += count
                        blockIndex += 1
                    }
                }
            }
        }
    }
}

private func processBlocksInPlace(
    stage: RealtimePitchShiftStage,
    store: PitchShiftControlStore,
    left: inout [Float],
    right: inout [Float],
    blockSizes: [Int]
) {
    let totalFrames = min(left.count, right.count)
    left.withUnsafeMutableBufferPointer { lPtr in
        right.withUnsafeMutableBufferPointer { rPtr in
            guard let baseL = lPtr.baseAddress, let baseR = rPtr.baseAddress else {
                return
            }
            var offset = 0
            var blockIndex = 0
            while offset < totalFrames {
                let count = min(blockSizes[blockIndex % blockSizes.count], totalFrames - offset)
                stage.process(
                    inputLeft: UnsafePointer(baseL.advanced(by: offset)),
                    inputRight: UnsafePointer(baseR.advanced(by: offset)),
                    outputLeft: baseL.advanced(by: offset),
                    outputRight: baseR.advanced(by: offset),
                    frameCount: count,
                    controlPointer: UnsafePointer(store.pointer)
                )
                offset += count
                blockIndex += 1
            }
        }
    }
}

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
    defer { rawList.deallocate() }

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
