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

    // MARK: - Helpers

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
