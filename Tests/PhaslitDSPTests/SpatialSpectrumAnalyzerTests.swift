import Foundation
import Testing

@testable import PhaslitDSP

@Suite("SpatialSpectrumAnalyzer Tests")
struct SpatialSpectrumAnalyzerTests {
    @Test("Maps in-phase panned sine waves to expected pan columns")
    func mapsPannedSineWavesToExpectedPanColumns() throws {
        let sampleRate = 48_000.0
        let fftSize = 2048
        let testPans: [Float] = [-1.0, -0.5, 0.0, 0.5, 1.0]
        let frequencyHz = 1_000.0
        let config = SpatialSpectrumGridConfiguration()
        guard let targetBand = config.bandIndex(forFrequencyHz: Float(frequencyHz)) else {
            Issue.record("Expected valid band for 1_000 Hz")
            return
        }

        for targetPan in testPans {
            let buffer = SpatialSpectrumBuffer(configuration: config)
            let analyzer = SpatialSpectrumAnalyzer(
                fftSize: fftSize,
                sampleRate: sampleRate,
                buffer: buffer,
                attackFactor: 1.0,
                releaseFactor: 1.0
            )
            let pipeline = try StereoSTFTPipeline(
                configuration: DSPConfiguration(fftSize: fftSize, hopSize: 512),
                sampleRate: sampleRate
            )

            let (left, right) = synthesizeTone(
                frequencyHz: frequencyHz,
                pan: targetPan,
                amplitude: 0.5,
                phaseShiftRadians: 0.0,
                sampleRate: sampleRate,
                frameCount: 8_192
            )
            runAnalysis(pipeline: pipeline, analyzer: analyzer, left: left, right: right)

            let snapshot = buffer.latestSnapshot()
            #expect(!snapshot.isSilent)

            let expectedCol = Int(((Double(targetPan) + 1.0) * 0.5 * Double(config.panColumns - 1)).rounded())
            var bestCol = 0
            var bestValue: Float = -1.0
            for col in 0..<config.panColumns {
                let value = snapshot.value(panIndex: col, bandIndex: targetBand)
                if value > bestValue {
                    bestValue = value
                    bestCol = col
                }
            }

            #expect(bestValue > 0.5)
            #expect(
                abs(bestCol - expectedCol) <= 1,
                "Pan \(targetPan) peaked at col \(bestCol), expected \(expectedCol)"
            )
        }
    }

    @Test("Routes anti-phase side signals to extreme left/right columns instead of center")
    func routesAntiPhaseSignalsToSides() throws {
        let sampleRate = 48_000.0
        let config = SpatialSpectrumGridConfiguration()
        guard let targetBand = config.bandIndex(forFrequencyHz: 1_000.0) else {
            Issue.record("Expected valid band for 1_000 Hz")
            return
        }

        let buffer = SpatialSpectrumBuffer(configuration: config)
        let analyzer = SpatialSpectrumAnalyzer(
            fftSize: 2048,
            sampleRate: sampleRate,
            buffer: buffer,
            attackFactor: 1.0,
            releaseFactor: 1.0
        )
        let pipeline = try StereoSTFTPipeline(sampleRate: sampleRate)

        let (left, right) = synthesizeTone(
            frequencyHz: 1_000.0,
            pan: 0.0,
            amplitude: 0.5,
            phaseShiftRadians: Double.pi,
            sampleRate: sampleRate,
            frameCount: 8_192
        )
        runAnalysis(pipeline: pipeline, analyzer: analyzer, left: left, right: right)

        let snapshot = buffer.latestSnapshot()
        let centerCol = config.panColumns / 2
        let leftEdge = snapshot.value(panIndex: 0, bandIndex: targetBand)
        let rightEdge = snapshot.value(panIndex: config.panColumns - 1, bandIndex: targetBand)
        let centerValue = snapshot.value(panIndex: centerCol, bandIndex: targetBand)

        #expect(leftEdge > 0.5)
        #expect(rightEdge > 0.5)
        #expect(centerValue == 0.0)
    }

    @Test("Resolves low, mid, and high frequencies to accurate logarithmic bands across sample rates")
    func resolvesFrequenciesAcrossSampleRates() throws {
        let config = SpatialSpectrumGridConfiguration()
        let frequencies: [Double] = [120.0, 1_000.0, 8_000.0]
        let sampleRates: [Double] = [44_100.0, 48_000.0, 96_000.0]

        for freq in frequencies {
            guard let expectedBand = config.bandIndex(forFrequencyHz: Float(freq)) else {
                Issue.record("Missing expected band for \(freq) Hz")
                continue
            }

            for rate in sampleRates {
                let peakBand = try peakBandForSine(frequencyHz: freq, sampleRate: rate, config: config)
                #expect(
                    abs(peakBand - expectedBand) <= 1,
                    "Freq \(freq) Hz at \(rate) Hz peaked in band \(peakBand), expected \(expectedBand)"
                )
            }
        }

        // Verify 60 Hz sub-bass resolution at 44.1 / 48 kHz and nearest-bin behavior at 96 kHz.
        guard let expected60HzBand = config.bandIndex(forFrequencyHz: 60.0) else {
            Issue.record("Missing expected band for 60 Hz")
            return
        }
        for rate in [44_100.0, 48_000.0] {
            let peakBand = try peakBandForSine(frequencyHz: 60.0, sampleRate: rate, config: config)
            #expect(abs(peakBand - expected60HzBand) <= 1)
        }
        let peakAt96k = try peakBandForSine(frequencyHz: 60.0, sampleRate: 96_000.0, config: config)
        let nearest96kBinHz = Float(96_000.0 / 2_048.0)
        if let expectedNearest96kBand = config.bandIndex(forFrequencyHz: nearest96kBinHz) {
            #expect(abs(peakAt96k - expectedNearest96kBand) <= 1)
        }
    }

    @Test("Low-frequency logarithmic bands contain no empty gaps under broadband excitation")
    func lowFrequencyBandsHaveNoGaps() throws {
        let sampleRate = 48_000.0
        let config = SpatialSpectrumGridConfiguration()
        let buffer = SpatialSpectrumBuffer(configuration: config)
        let analyzer = SpatialSpectrumAnalyzer(
            fftSize: 2048,
            sampleRate: sampleRate,
            buffer: buffer,
            attackFactor: 1.0,
            releaseFactor: 1.0
        )
        let pipeline = try StereoSTFTPipeline(sampleRate: sampleRate)

        let frameCount = 8_192
        var mono = [Float](repeating: 0.0, count: frameCount)
        // Deterministic pseudo-random broadband excitation centered at pan = 0.
        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        for i in 0..<frameCount {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let unit = Float((state >> 33) & 0xFFFF_FFFF) / Float(UInt32.max)
            mono[i] = (unit * 2.0 - 1.0) * 0.25
        }
        let scale = Float(sqrt(0.5))
        let left = mono.map { $0 * scale }
        let right = mono.map { $0 * scale }
        runAnalysis(pipeline: pipeline, analyzer: analyzer, left: left, right: right)

        let snapshot = buffer.latestSnapshot()
        let centerCol = config.panColumns / 2
        for band in 0..<config.frequencyBands {
            let bounds = config.bandFrequencyBounds(for: band)
            if Double(bounds.highHz) < sampleRate * 0.5 {
                #expect(
                    snapshot.value(panIndex: centerCol, bandIndex: band) > 0.0,
                    "Band \(band) (\(bounds.lowHz)-\(bounds.highHz) Hz) should not be empty"
                )
            }
        }
    }

    @Test("Handles attack/release smoothing, silence decay, reset, and inactive consumer skip")
    func smoothingResetAndConsumerToggle() throws {
        let sampleRate = 48_000.0
        let config = SpatialSpectrumGridConfiguration()
        let buffer = SpatialSpectrumBuffer(configuration: config)
        let analyzer = SpatialSpectrumAnalyzer(
            fftSize: 2048,
            sampleRate: sampleRate,
            buffer: buffer,
            attackFactor: 0.7,
            releaseFactor: 0.25
        )
        let pipeline = try StereoSTFTPipeline(sampleRate: sampleRate)

        let (toneL, toneR) = synthesizeTone(
            frequencyHz: 1_000.0,
            pan: 0.0,
            amplitude: 0.5,
            phaseShiftRadians: 0.0,
            sampleRate: sampleRate,
            frameCount: 8_192
        )
        runAnalysis(pipeline: pipeline, analyzer: analyzer, left: toneL, right: toneR)

        var snapshot = buffer.latestSnapshot()
        #expect(!snapshot.isSilent)
        let activeSequence = snapshot.frameSequence

        // When consumer is inactive, analyzer skips publishing new frames.
        buffer.setConsumerActive(false)
        runAnalysis(pipeline: pipeline, analyzer: analyzer, left: toneL, right: toneR)
        snapshot = buffer.latestSnapshot()
        #expect(snapshot.frameSequence == activeSequence)

        // Reset clears smoothed state and publishes a silent frame.
        analyzer.reset()
        let didConsumeReset = buffer.readLatest(into: &snapshot)
        #expect(didConsumeReset)
        #expect(snapshot.isSilent)
        #expect(snapshot.cells.allSatisfy { $0 == 0.0 })

        // Re-enable, excite, then feed silence until release decays to silent floor.
        buffer.setConsumerActive(true)
        runAnalysis(pipeline: pipeline, analyzer: analyzer, left: toneL, right: toneR)
        #expect(!buffer.latestSnapshot().isSilent)

        let silence = [Float](repeating: 0.0, count: 48_000)
        runAnalysis(pipeline: pipeline, analyzer: analyzer, left: silence, right: silence)
        let afterSilence = buffer.latestSnapshot()
        #expect(afterSilence.isSilent)
    }

    @Test("Displays uncorrelated double-tracked hard-L/R sources predominantly at the left and right edges")
    func displaysDoubleTrackedSourcesAtEdges() throws {
        let sampleRate = 48_000.0
        let config = SpatialSpectrumGridConfiguration()
        let buffer = SpatialSpectrumBuffer(configuration: config)
        let analyzer = SpatialSpectrumAnalyzer(
            fftSize: 2048,
            sampleRate: sampleRate,
            buffer: buffer,
            attackFactor: 0.65,
            releaseFactor: 0.20
        )
        let pipeline = try StereoSTFTPipeline(sampleRate: sampleRate)

        let frameCount = 48_000
        let left = synthesizeUncorrelatedBroadband(seed: 0x1001_2002_3003_4004, frameCount: frameCount)
        let right = synthesizeUncorrelatedBroadband(seed: 0x8008_7007_6006_5005, frameCount: frameCount)
        runAnalysis(pipeline: pipeline, analyzer: analyzer, left: left, right: right)

        let snapshot = buffer.latestSnapshot()
        #expect(!snapshot.isSilent)

        let centerCol = config.panColumns / 2
        let rightCol = config.panColumns - 1
        var leftEdgeSum = 0.0
        var rightEdgeSum = 0.0
        var centerSum = 0.0
        var midBandCount = 0

        for band in 0..<config.frequencyBands {
            let bounds = config.bandFrequencyBounds(for: band)
            if bounds.centerHz >= 250.0 && bounds.centerHz <= 4_000.0 {
                leftEdgeSum += Double(snapshot.value(panIndex: 0, bandIndex: band))
                rightEdgeSum += Double(snapshot.value(panIndex: rightCol, bandIndex: band))
                centerSum += Double(snapshot.value(panIndex: centerCol, bandIndex: band))
                midBandCount += 1
            }
        }

        let avgLeftEdge = leftEdgeSum / Double(max(1, midBandCount))
        let avgRightEdge = rightEdgeSum / Double(max(1, midBandCount))
        let avgCenter = centerSum / Double(max(1, midBandCount))

        #expect(avgLeftEdge > 0.45, "Expected strong energy at left edge (got \(avgLeftEdge))")
        #expect(avgRightEdge > 0.45, "Expected strong energy at right edge (got \(avgRightEdge))")
        #expect(
            avgLeftEdge > avgCenter + 0.15,
            "Left edge (\(avgLeftEdge)) should clearly exceed center ghost (\(avgCenter))"
        )
        #expect(
            avgRightEdge > avgCenter + 0.15,
            "Right edge (\(avgRightEdge)) should clearly exceed center ghost (\(avgCenter))"
        )
    }

    @Test("Displays both L/R double-tracked guitar edges and center vocal simultaneously on 2D map")
    func displaysDoubleTrackEdgesAndCenterSimultaneously() throws {
        let sampleRate = 48_000.0
        let config = SpatialSpectrumGridConfiguration()
        guard let vocalBand = config.bandIndex(forFrequencyHz: 1_000.0) else {
            Issue.record("Expected valid band for 1_000 Hz")
            return
        }
        let buffer = SpatialSpectrumBuffer(configuration: config)
        let analyzer = SpatialSpectrumAnalyzer(
            fftSize: 2048,
            sampleRate: sampleRate,
            buffer: buffer,
            attackFactor: 0.65,
            releaseFactor: 0.20
        )
        let pipeline = try StereoSTFTPipeline(sampleRate: sampleRate)

        let frameCount = 48_000
        let rawL = synthesizeUncorrelatedBroadband(seed: 0xAA01_BB02, frameCount: frameCount)
        let rawR = synthesizeUncorrelatedBroadband(seed: 0xCC03_DD04, frameCount: frameCount)
        let (vocalL, vocalR) = synthesizeTone(
            frequencyHz: 1_000.0,
            pan: 0.0,
            amplitude: 0.4,
            phaseShiftRadians: 0.0,
            sampleRate: sampleRate,
            frameCount: frameCount
        )

        var left = [Float](repeating: 0, count: frameCount)
        var right = [Float](repeating: 0, count: frameCount)
        for index in 0..<frameCount {
            left[index] = rawL[index] + vocalL[index]
            right[index] = rawR[index] + vocalR[index]
        }

        runAnalysis(pipeline: pipeline, analyzer: analyzer, left: left, right: right)
        let snapshot = buffer.latestSnapshot()

        let centerCol = config.panColumns / 2
        let midLeftCol = config.panColumns / 4
        let rightCol = config.panColumns - 1

        // At the center vocal frequency band, center should shine brightly.
        let centerAtVocal = snapshot.value(panIndex: centerCol, bandIndex: vocalBand)
        #expect(centerAtVocal > 0.55, "Expected center vocal peak at 1 kHz (got \(centerAtVocal))")

        // Across non-vocal guitar bands (e.g., 300-700 Hz), L and R edges dominate over mid-pan columns.
        var edgeSum = 0.0
        var midPanSum = 0.0
        var count = 0
        for band in 0..<config.frequencyBands {
            let bounds = config.bandFrequencyBounds(for: band)
            if bounds.centerHz >= 300.0 && bounds.centerHz <= 700.0 {
                edgeSum +=
                    Double(snapshot.value(panIndex: 0, bandIndex: band))
                    + Double(snapshot.value(panIndex: rightCol, bandIndex: band))
                midPanSum +=
                    Double(snapshot.value(panIndex: midLeftCol, bandIndex: band))
                    + Double(snapshot.value(panIndex: rightCol - midLeftCol, bandIndex: band))
                count += 1
            }
        }
        let avgEdge = edgeSum / Double(max(1, count * 2))
        let avgMidPan = midPanSum / Double(max(1, count * 2))
        #expect(avgEdge > 0.45, "Expected strong L/R edge distribution in guitar band (got \(avgEdge))")
        #expect(avgEdge > avgMidPan + 0.25, "L/R edges (\(avgEdge)) should dominate mid-pan (\(avgMidPan))")
    }

    @Test("Resets covariance state when consumer toggles off and back on")
    func consumerReactivationClearsStaleCovariance() throws {
        let sampleRate = 48_000.0
        let config = SpatialSpectrumGridConfiguration()
        guard let targetBand = config.bandIndex(forFrequencyHz: 1_000.0) else {
            Issue.record("Expected valid band for 1_000 Hz")
            return
        }

        let buffer = SpatialSpectrumBuffer(configuration: config)
        let analyzer = SpatialSpectrumAnalyzer(
            fftSize: 2048,
            sampleRate: sampleRate,
            buffer: buffer,
            attackFactor: 1.0,
            releaseFactor: 1.0
        )
        let pipeline = try StereoSTFTPipeline(sampleRate: sampleRate)

        // Prime analyzer with a strong center tone, deactivate consumer, then reactivate on an anti-phase tone.
        let (centerL, centerR) = synthesizeTone(
            frequencyHz: 1_000.0,
            pan: 0.0,
            amplitude: 0.6,
            phaseShiftRadians: 0.0,
            sampleRate: sampleRate,
            frameCount: 8_192
        )
        runAnalysis(pipeline: pipeline, analyzer: analyzer, left: centerL, right: centerR)

        buffer.setConsumerActive(false)
        runAnalysis(pipeline: pipeline, analyzer: analyzer, left: centerL, right: centerR)
        pipeline.reset()
        buffer.setConsumerActive(true)

        let (antiL, antiR) = synthesizeTone(
            frequencyHz: 1_000.0,
            pan: 0.0,
            amplitude: 0.5,
            phaseShiftRadians: Double.pi,
            sampleRate: sampleRate,
            frameCount: 4_096
        )
        runAnalysis(pipeline: pipeline, analyzer: analyzer, left: antiL, right: antiR)

        let snapshot = buffer.latestSnapshot()
        let centerCol = config.panColumns / 2
        #expect(snapshot.value(panIndex: 0, bandIndex: targetBand) > 0.5)
        #expect(snapshot.value(panIndex: config.panColumns - 1, bandIndex: targetBand) > 0.5)
        #expect(snapshot.value(panIndex: centerCol, bandIndex: targetBand) == 0.0)
    }

    // MARK: - Helpers

    private func synthesizeUncorrelatedBroadband(seed: UInt64, frameCount: Int) -> [Float] {
        var state = seed
        var output = [Float](repeating: 0.0, count: frameCount)
        var lpState: Float = 0.0
        for index in 0..<frameCount {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let unit = Float((state >> 33) & 0xFFFF_FFFF) / Float(UInt32.max)
            let white = (unit * 2.0 - 1.0) * 0.35
            lpState += 0.35 * (white - lpState)
            output[index] = lpState
        }
        return output
    }

    private func peakBandForSine(
        frequencyHz: Double,
        sampleRate: Double,
        config: SpatialSpectrumGridConfiguration
    ) throws -> Int {
        let buffer = SpatialSpectrumBuffer(configuration: config)
        let analyzer = SpatialSpectrumAnalyzer(
            fftSize: 2048,
            sampleRate: sampleRate,
            buffer: buffer,
            attackFactor: 1.0,
            releaseFactor: 1.0
        )
        let pipeline = try StereoSTFTPipeline(sampleRate: sampleRate)

        let (left, right) = synthesizeTone(
            frequencyHz: frequencyHz,
            pan: 0.0,
            amplitude: 0.5,
            phaseShiftRadians: 0.0,
            sampleRate: sampleRate,
            frameCount: 10_240
        )
        runAnalysis(pipeline: pipeline, analyzer: analyzer, left: left, right: right)

        let snapshot = buffer.latestSnapshot()
        #expect(snapshot.sampleRate == sampleRate)
        let centerCol = config.panColumns / 2
        var peakBand = 0
        var peakValue: Float = -1.0
        for band in 0..<config.frequencyBands {
            let val = snapshot.value(panIndex: centerCol, bandIndex: band)
            if val > peakValue {
                peakValue = val
                peakBand = band
            }
        }
        #expect(peakValue > 0.4)
        return peakBand
    }

    @Test("Low-latency FFT 1024 / Hop 256 maps pan columns accurately and normalizes smoothing in physical time")
    func lowLatencyFFTSizeAccuracyAndPhysicalTimeSmoothing() throws {
        let sampleRate = 48_000.0
        let config = SpatialSpectrumGridConfiguration()
        guard let targetBand = config.bandIndex(forFrequencyHz: 1_000.0) else {
            Issue.record("Expected valid band for 1_000 Hz")
            return
        }

        // Verify pan accuracy at FFT 1024 / Hop 256.
        let buffer1024 = SpatialSpectrumBuffer(configuration: config)
        let analyzer1024 = SpatialSpectrumAnalyzer(
            fftSize: DSPFFTPreset.lowLatency.fftSize,
            sampleRate: sampleRate,
            buffer: buffer1024,
            attackFactor: 1.0,
            releaseFactor: 1.0
        )
        let pipeline1024 = try StereoSTFTPipeline(
            configuration: .lowLatency,
            sampleRate: sampleRate
        )
        let (left, right) = synthesizeTone(
            frequencyHz: 1_000.0,
            pan: -0.5,
            amplitude: 0.5,
            phaseShiftRadians: 0.0,
            sampleRate: sampleRate,
            frameCount: 8_192
        )
        runAnalysis(pipeline: pipeline1024, analyzer: analyzer1024, left: left, right: right)
        let snapshot1024 = buffer1024.latestSnapshot()
        let expectedCol = Int(((-0.5 + 1.0) * 0.5 * Double(config.panColumns - 1)).rounded())
        var bestCol = 0
        var bestVal: Float = -1
        for col in 0..<config.panColumns {
            let v = snapshot1024.value(panIndex: col, bandIndex: targetBand)
            if v > bestVal {
                bestVal = v
                bestCol = col
            }
        }
        #expect(bestVal > 0.5)
        #expect(abs(bestCol - expectedCol) <= 1)

        // Verify release decay over identical physical silence duration (~100 ms) is consistent
        // between FFT 2048 / Hop 512 and FFT 1024 / Hop 256.
        let silenceFrames = 4_800  // 100 ms @ 48 kHz
        let silence = [Float](repeating: 0.0, count: silenceFrames)

        let smoothBuf2048 = SpatialSpectrumBuffer(configuration: config)
        let smoothAnalyzer2048 = SpatialSpectrumAnalyzer(
            fftSize: 2048,
            sampleRate: sampleRate,
            buffer: smoothBuf2048
        )
        let smoothPipe2048 = try StereoSTFTPipeline(configuration: .standard, sampleRate: sampleRate)
        runAnalysis(pipeline: smoothPipe2048, analyzer: smoothAnalyzer2048, left: left, right: right)
        let peak2048 = smoothBuf2048.latestSnapshot().peakNormalizedLevel
        runAnalysis(pipeline: smoothPipe2048, analyzer: smoothAnalyzer2048, left: silence, right: silence)
        let decayed2048 = smoothBuf2048.latestSnapshot().peakNormalizedLevel

        let smoothBuf1024 = SpatialSpectrumBuffer(configuration: config)
        let smoothAnalyzer1024 = SpatialSpectrumAnalyzer(
            fftSize: 1024,
            sampleRate: sampleRate,
            buffer: smoothBuf1024
        )
        let smoothPipe1024 = try StereoSTFTPipeline(configuration: .lowLatency, sampleRate: sampleRate)
        runAnalysis(pipeline: smoothPipe1024, analyzer: smoothAnalyzer1024, left: left, right: right)
        let peak1024 = smoothBuf1024.latestSnapshot().peakNormalizedLevel
        runAnalysis(pipeline: smoothPipe1024, analyzer: smoothAnalyzer1024, left: silence, right: silence)
        let decayed1024 = smoothBuf1024.latestSnapshot().peakNormalizedLevel

        #expect(peak2048 > 0.5 && peak1024 > 0.5)
        #expect(decayed2048 < peak2048 && decayed1024 < peak1024)
        #expect(abs(decayed2048 - decayed1024) < 0.15)
    }

    private func synthesizeTone(
        frequencyHz: Double,
        pan: Float,
        amplitude: Float,
        phaseShiftRadians: Double,
        sampleRate: Double,
        frameCount: Int
    ) -> ([Float], [Float]) {
        let theta = (Double(pan) + 1.0) * (Double.pi * 0.25)
        let gainL = Float(cos(theta)) * amplitude
        let gainR = Float(sin(theta)) * amplitude
        let omega = (2.0 * Double.pi * frequencyHz) / sampleRate

        var left = [Float](repeating: 0.0, count: frameCount)
        var right = [Float](repeating: 0.0, count: frameCount)
        for i in 0..<frameCount {
            let phase = omega * Double(i)
            left[i] = gainL * Float(sin(phase))
            right[i] = gainR * Float(sin(phase + phaseShiftRadians))
        }
        return (left, right)
    }

    private func runAnalysis(
        pipeline: StereoSTFTPipeline,
        analyzer: SpatialSpectrumAnalyzer,
        left: [Float],
        right: [Float]
    ) {
        var outL = [Float](repeating: 0.0, count: left.count)
        var outR = [Float](repeating: 0.0, count: right.count)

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
                            frameCount: left.count
                        ) { spectrum in
                            analyzer.analyze(spectrum)
                        }
                    }
                }
            }
        }
    }
}
