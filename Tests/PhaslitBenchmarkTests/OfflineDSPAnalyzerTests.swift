import AVFAudio
import Foundation
import PhaslitDSP
import Testing

@testable import PhaslitBenchmark

@Suite("OfflineDSPAnalyzer Tests")
struct OfflineDSPAnalyzerTests {
    private static let sampleRate: Double = 48_000.0

    @Test("Analyzes synthetic double-track + center mix WAV across FFT 2048 and 1024")
    func analyzesSyntheticMixAcrossFFTSizes() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let frameCount = 65_536
        let (left, right) = synthesizeDoubleTrackMix(frameCount: frameCount, sampleRate: Self.sampleRate)
        let wavURL = try writeWAVFile(
            in: tempDir,
            name: "synthetic-mix.wav",
            sampleRate: Self.sampleRate,
            channels: [left, right]
        )

        let audio = try AudioFileLoader.load(path: wavURL.path)
        #expect(audio.sampleRate == Self.sampleRate)
        #expect(audio.sourceChannelCount == 2)
        #expect(audio.frameCount == frameCount)

        for config in [
            DSPConfiguration(fftSize: 2048, hopSize: 512),
            DSPConfiguration(fftSize: 1024, hopSize: 256),
        ] {
            let report = try OfflineDSPAnalyzer.analyze(audio: audio, configuration: config)
            #expect(report.dspConfiguration == config)
            #expect(report.scenarioResults.count == AnalysisScenario.defaultScenarios.count)
            #expect(report.inputMetrics.leftRMSDB.isFinite)
            #expect(report.inputMetrics.rightRMSDB.isFinite)
            #expect(report.inputMetrics.lrCorrelation > 0.05 && report.inputMetrics.lrCorrelation < 0.95)

            let byName = Dictionary(uniqueKeysWithValues: report.scenarioResults.map { ($0.scenario.name, $0) })

            let hardL = try #require(byName["Hard L Isolate"])
            let hardR = try #require(byName["Hard R Isolate"])
            let leftGuitar = try #require(byName["Left Guitar"])
            let rightGuitar = try #require(byName["Right Guitar"])
            let vocalIsolate = try #require(byName["Vocal Isolate"])
            let vocalCut = try #require(byName["Vocal Cut"])
            let bassFocus = try #require(byName["Bass Focus"])

            let hardLDeltaL = try #require(hardL.deltaLeftDB)
            let hardLDeltaR = try #require(hardL.deltaRightDB)
            #expect(hardLDeltaL > -12.0, "Hard L Isolate should retain left channel energy (got \(hardLDeltaL) dB)")
            #expect(
                hardLDeltaR < -30.0,
                "Hard L Isolate should strongly suppress right channel (got \(hardLDeltaR) dB)"
            )
            #expect(hardL.meanGainL > hardL.meanGainR * 5.0)
            #expect(hardL.relativeGainDeltaL < 0.35)

            let hardRDeltaL = try #require(hardR.deltaLeftDB)
            let hardRDeltaR = try #require(hardR.deltaRightDB)
            #expect(hardRDeltaR > -12.0, "Hard R Isolate should retain right channel energy (got \(hardRDeltaR) dB)")
            #expect(hardRDeltaL < -30.0, "Hard R Isolate should strongly suppress left channel (got \(hardRDeltaL) dB)")
            #expect(hardR.meanGainR > hardR.meanGainL * 5.0)

            let lgDeltaL = try #require(leftGuitar.deltaLeftDB)
            let lgDeltaR = try #require(leftGuitar.deltaRightDB)
            #expect(lgDeltaL > lgDeltaR + 15.0)

            let rgDeltaL = try #require(rightGuitar.deltaLeftDB)
            let rgDeltaR = try #require(rightGuitar.deltaRightDB)
            #expect(rgDeltaR > rgDeltaL + 15.0)

            let inputMS = try #require(report.inputMetrics.midSideRatioDB)
            let vocalIsoMS = try #require(vocalIsolate.outputMidSideRatioDB)
            let vocalCutMS = try #require(vocalCut.outputMidSideRatioDB)
            #expect(vocalIsoMS > inputMS + 3.0, "Vocal Isolate should boost M-S ratio")
            #expect(vocalCutMS < inputMS - 1.0, "Vocal Cut should reduce M-S ratio while preserving sub-150Hz bass")
            #expect(vocalIsoMS - vocalCutMS > 6.0, "Vocal Isolate and Vocal Cut should clearly diverge in M-S ratio")

            let bassMS = try #require(bassFocus.outputMidSideRatioDB)
            #expect(bassMS > 40.0 || bassMS.isInfinite, "Bass Focus (monoMonitor) should output mono")
            #expect(bassFocus.activeSamplesL > 0)

            let dist = report.spectrumDistribution
            let cols = dist.gridConfiguration.panColumns
            #expect(dist.analyzedHopCount > 0)
            #expect(dist.panPositions.count == cols)
            #expect(dist.fullBandColumnMeans.count == cols)
            #expect(dist.midBandColumnMeans.count == cols)
            for value in dist.fullBandColumnMeans + dist.midBandColumnMeans {
                #expect(value >= 0.0 && value <= 1.0)
            }

            // Double-tracked L/R + center mix should show energy at left edge, center, and right edge.
            let centerCol = cols / 2
            #expect(dist.midBandColumnMeans[0] > 0.15)
            #expect(dist.midBandColumnMeans[centerCol] > 0.15)
            #expect(dist.midBandColumnMeans[cols - 1] > 0.15)

            let formatted = ReportFormatter.format(report)
            #expect(formatted.contains("Phaslit Offline DSP Analysis"))
            #expect(formatted.contains("FFT=\(config.fftSize)"))
            #expect(formatted.contains("Hard L Isolate"))
            #expect(formatted.contains("Bass Focus"))
            #expect(formatted.contains("2D Spectrum Map"))
            #expect(!formatted.contains("nan"))
            #expect(!formatted.contains("NaN"))
        }
    }

    @Test("Supports --section slicing and rejects out-of-range section starts")
    func supportsSectionSlicing() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let frameCount = Int(Self.sampleRate * 2.0)
        let (left, right) = synthesizeDoubleTrackMix(frameCount: frameCount, sampleRate: Self.sampleRate)
        let wavURL = try writeWAVFile(
            in: tempDir,
            name: "section-test.wav",
            sampleRate: Self.sampleRate,
            channels: [left, right]
        )

        let section = SectionRange(startSeconds: 0.5, endSeconds: 1.5)
        let sliced = try AudioFileLoader.load(path: wavURL.path, section: section)
        #expect(sliced.frameCount == Int(Self.sampleRate))
        #expect(abs(sliced.sectionStartSeconds - 0.5) < 1e-3)
        #expect(abs(sliced.sectionEndSeconds - 1.5) < 1e-3)

        #expect(throws: AudioLoadError.sectionOutOfRange(startSeconds: 3.0, durationSeconds: 2.0)) {
            _ = try AudioFileLoader.load(
                path: wavURL.path,
                section: SectionRange(startSeconds: 3.0, endSeconds: 4.0)
            )
        }
    }

    @Test("Formats English AudioLoadError descriptions with embedded context")
    func formatsEnglishAudioLoadErrorDescriptions() {
        let cases: [(AudioLoadError, [String])] = [
            (.fileNotFound("/tmp/missing.wav"), ["not found", "/tmp/missing.wav"]),
            (.openFailed(path: "/tmp/bad.wav", reason: "corrupt"), ["/tmp/bad.wav", "corrupt"]),
            (.invalidFormat("channelCount=0"), ["channelCount=0"]),
            (.emptyAudio("/tmp/empty.wav"), ["/tmp/empty.wav"]),
            (.sectionOutOfRange(startSeconds: 3.0, durationSeconds: 2.0), ["3.00s", "2.00s"]),
            (.readFailed("buffer error"), ["buffer error"]),
        ]

        let descriptions = cases.map { $0.0.errorDescription }
        #expect(Set(descriptions.compactMap { $0 }).count == cases.count)
        for (error, expectedSubstrings) in cases {
            let description = error.errorDescription ?? ""
            for expected in expectedSubstrings {
                #expect(description.contains(expected))
            }
        }
    }

    @Test("Handles mono and silent WAV inputs cleanly without NaN output")
    func handlesMonoAndSilentInputs() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let frameCount = 24_576
        var mono = [Float](repeating: 0.0, count: frameCount)
        for index in 0..<frameCount {
            let t = Double(index) / Self.sampleRate
            mono[index] = 0.25 * Float(sin(2.0 * Double.pi * 440.0 * t))
        }
        let monoURL = try writeWAVFile(
            in: tempDir,
            name: "mono.wav",
            sampleRate: Self.sampleRate,
            channels: [mono]
        )

        let monoAudio = try AudioFileLoader.load(path: monoURL.path)
        #expect(monoAudio.sourceChannelCount == 1)
        let monoReport = try OfflineDSPAnalyzer.analyze(audio: monoAudio)
        #expect(abs(monoReport.inputMetrics.lrCorrelation - 1.0) < 1e-4)
        let monoText = ReportFormatter.format(monoReport)
        #expect(monoText.contains("mono duplicated to stereo"))
        #expect(!monoText.contains("nan"))

        let silence = [Float](repeating: 0.0, count: frameCount)
        let silentURL = try writeWAVFile(
            in: tempDir,
            name: "silence.wav",
            sampleRate: Self.sampleRate,
            channels: [silence, silence]
        )
        let silentAudio = try AudioFileLoader.load(path: silentURL.path)
        let silentReport = try OfflineDSPAnalyzer.analyze(audio: silentAudio)
        #expect(silentReport.inputMetrics.midSideRatioDB == nil)
        let silentText = ReportFormatter.format(silentReport)
        #expect(silentText.contains("N/A"))
        #expect(!silentText.contains("nan"))
        #expect(!silentText.contains("NaN"))
    }

    @Test("CLI entry point runs end-to-end for help, valid WAV, and missing file")
    func cliEntryPointEndToEnd() throws {
        var helpStdout: [String] = []
        var helpStderr: [String] = []
        let helpStatus = PhaslitAnalyzeCommand.run(
            arguments: ["--help"],
            stdout: { helpStdout.append($0) },
            stderr: { helpStderr.append($0) }
        )
        #expect(helpStatus == 0)
        #expect(helpStdout.joined().contains("Usage:"))
        #expect(helpStderr.isEmpty)

        var missingStdout: [String] = []
        var missingStderr: [String] = []
        let missingStatus = PhaslitAnalyzeCommand.run(
            arguments: ["/nonexistent/phaslit-missing-file.wav"],
            stdout: { missingStdout.append($0) },
            stderr: { missingStderr.append($0) }
        )
        #expect(missingStatus == 1)
        #expect(missingStdout.isEmpty)
        #expect(missingStderr.joined().contains("Error:"))

        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (left, right) = synthesizeDoubleTrackMix(frameCount: 24_576, sampleRate: Self.sampleRate)
        let wavURL = try writeWAVFile(
            in: tempDir,
            name: "cli-e2e.wav",
            sampleRate: Self.sampleRate,
            channels: [left, right]
        )

        var runStdout: [String] = []
        var runStderr: [String] = []
        let runStatus = PhaslitAnalyzeCommand.run(
            arguments: [wavURL.path, "--fft-size", "1024"],
            stdout: { runStdout.append($0) },
            stderr: { runStderr.append($0) }
        )
        #expect(runStatus == 0)
        #expect(runStderr.isEmpty)
        let output = runStdout.joined(separator: "\n")
        #expect(output.contains("FFT=1024 | Hop=256"))
        #expect(output.contains("Axis:        space (stereo pan)"))
        #expect(output.contains("Left Guitar"))
        #expect(output.contains("Vocal Isolate"))

        var invalidAxisStdout: [String] = []
        var invalidAxisStderr: [String] = []
        let invalidAxisStatus = PhaslitAnalyzeCommand.run(
            arguments: [wavURL.path, "--axis", "foo"],
            stdout: { invalidAxisStdout.append($0) },
            stderr: { invalidAxisStderr.append($0) }
        )
        #expect(invalidAxisStatus == 1)
        #expect(invalidAxisStdout.isEmpty)
        let invalidAxisError = invalidAxisStderr.joined(separator: "\n")
        #expect(invalidAxisError.contains("Error:"))
        #expect(invalidAxisError.contains("foo"))

        var motionStdout: [String] = []
        var motionStderr: [String] = []
        let motionStatus = PhaslitAnalyzeCommand.run(
            arguments: [wavURL.path, "--fft-size", "1024", "--axis", "motion"],
            stdout: { motionStdout.append($0) },
            stderr: { motionStderr.append($0) }
        )
        #expect(motionStatus == 0)
        #expect(motionStderr.isEmpty)
        let motionOutput = motionStdout.joined(separator: "\n")
        #expect(motionOutput.contains("Axis:        motion (temporal contrast)"))
        #expect(motionOutput.contains("Steady Isolate"))
        #expect(motionOutput.contains("Lead Isolate"))
        #expect(motionOutput.contains("Key Motion (Mid):"))
        #expect(!motionOutput.contains("nan"))
        #expect(!motionOutput.contains("NaN"))
    }

    @Test("Analyzes mono and stereo WAV inputs along the Motion axis")
    func analyzesMonoAndStereoInputsOnMotionAxis() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let frameCount = Int(Self.sampleRate * 1.5)
        let monoSamples = synthesizeMotionContrastSignal(frameCount: frameCount, sampleRate: Self.sampleRate)
        let monoURL = try writeWAVFile(
            in: tempDir,
            name: "motion-mono.wav",
            sampleRate: Self.sampleRate,
            channels: [monoSamples]
        )

        let monoAudio = try AudioFileLoader.load(path: monoURL.path)
        let config = DSPConfiguration(fftSize: 1024, hopSize: 256)
        let monoMotionReport = try OfflineDSPAnalyzer.analyze(
            audio: monoAudio,
            configuration: config,
            axis: .motion
        )
        let monoSpaceReport = try OfflineDSPAnalyzer.analyze(
            audio: monoAudio,
            configuration: config,
            axis: .space
        )

        #expect(monoMotionReport.axis == .motion)
        #expect(monoSpaceReport.axis == .space)
        #expect(monoMotionReport.scenarioResults.count == AnalysisScenario.defaultMotionScenarios.count)
        let monoByName = Dictionary(
            uniqueKeysWithValues: monoMotionReport.scenarioResults.map { ($0.scenario.name, $0) }
        )
        for result in monoMotionReport.scenarioResults {
            #expect(result.scenario.parameters.axis == .motion)
            #expect(result.activeSamplesL > 0)
            #expect(result.meanGainL.isFinite && result.meanGainL >= 0.0)
            #expect(result.meanGainR.isFinite && result.meanGainR >= 0.0)
        }
        for scenarioName in ["Steady Isolate", "Lead Isolate", "Lead Cut"] {
            let result = try #require(monoByName[scenarioName])
            let dL = try #require(result.deltaLeftDB)
            let dR = try #require(result.deltaRightDB)
            #expect(dL.isFinite && dR.isFinite)
            #expect(abs(dL - dR) < 1e-3, "\(scenarioName) should apply identical L/R gain on mono input")
        }
        let leadIsolate = try #require(monoByName["Lead Isolate"])
        let leadCut = try #require(monoByName["Lead Cut"])
        let leadIsoDeltaL = try #require(leadIsolate.deltaLeftDB)
        let leadCutDeltaL = try #require(leadCut.deltaLeftDB)
        #expect(
            abs(leadIsoDeltaL - leadCutDeltaL) > 1.0 || abs(leadIsolate.meanGainL - leadCut.meanGainL) > 0.05,
            "Lead Isolate and Lead Cut should diverge on mono motion-contrast input"
        )

        let dist = monoMotionReport.spectrumDistribution
        let spaceDist = monoSpaceReport.spectrumDistribution
        #expect(dist.analyzedHopCount > 0)
        for value in dist.fullBandColumnMeans + dist.midBandColumnMeans {
            #expect(value >= 0.0 && value <= 1.0)
        }
        let centerCol = dist.gridConfiguration.panColumns / 2
        let spaceNonCenterMax =
            spaceDist.midBandColumnMeans.enumerated()
            .filter { $0.offset != centerCol }
            .map(\.element)
            .max() ?? 0.0
        let motionNonCenterMax =
            dist.midBandColumnMeans.enumerated()
            .filter { $0.offset != centerCol }
            .map(\.element)
            .max() ?? 0.0
        #expect(spaceDist.midBandColumnMeans[centerCol] > spaceNonCenterMax)
        #expect(
            motionNonCenterMax > spaceNonCenterMax,
            "Motion axis should distribute steady/transient energy off center on mono input"
        )

        let customReport = try OfflineDSPAnalyzer.analyze(
            audio: monoAudio,
            configuration: config,
            axis: .motion,
            scenarios: [AnalysisScenario.defaultScenarios[0]]
        )
        #expect(customReport.axis == .motion)
        #expect(customReport.scenarioResults.count == 1)
        #expect(customReport.scenarioResults[0].scenario.parameters.axis == .motion)

        let monoText = ReportFormatter.format(monoMotionReport)
        #expect(monoText.contains("Axis:        motion (temporal contrast)"))
        #expect(monoText.contains("mono duplicated to stereo"))
        #expect(monoText.contains("motion cols"))
        #expect(monoText.contains("Axis: motion"))
        #expect(monoText.contains("Steady Isolate"))
        #expect(monoText.contains("Lead Isolate"))
        #expect(monoText.contains("m=+1.00"))
        #expect(!monoText.contains("nan"))
        #expect(!monoText.contains("NaN"))

        var cliStdout: [String] = []
        var cliStderr: [String] = []
        let cliStatus = PhaslitAnalyzeCommand.run(
            arguments: [monoURL.path, "--fft-size", "1024", "--axis=motion"],
            stdout: { cliStdout.append($0) },
            stderr: { cliStderr.append($0) }
        )
        #expect(cliStatus == 0)
        #expect(cliStderr.isEmpty)
        #expect(cliStdout.joined(separator: "\n").contains("Axis:        motion (temporal contrast)"))

        let (stereoL, stereoR) = synthesizeDoubleTrackMix(frameCount: frameCount, sampleRate: Self.sampleRate)
        let stereoURL = try writeWAVFile(
            in: tempDir,
            name: "motion-stereo.wav",
            sampleRate: Self.sampleRate,
            channels: [stereoL, stereoR]
        )
        let stereoAudio = try AudioFileLoader.load(path: stereoURL.path)
        let stereoMotionReport = try OfflineDSPAnalyzer.analyze(
            audio: stereoAudio,
            configuration: config,
            axis: .motion
        )
        #expect(stereoMotionReport.axis == .motion)
        #expect(stereoMotionReport.spectrumDistribution.analyzedHopCount > 0)
        for result in stereoMotionReport.scenarioResults {
            let dL = try #require(result.deltaLeftDB)
            let dR = try #require(result.deltaRightDB)
            #expect(dL.isFinite && dR.isFinite)
            if result.scenario.parameters.monoMonitor {
                let msRatio = try #require(result.outputMidSideRatioDB)
                #expect(msRatio > 40.0 || msRatio.isInfinite)
            } else {
                #expect(
                    abs(result.meanGainL - result.meanGainR) < 1e-3,
                    "\(result.scenario.name) should preserve stereo image with identical L/R motion gain"
                )
            }
        }
        let stereoFormatted = ReportFormatter.format(stereoMotionReport)
        #expect(stereoFormatted.contains("Axis:        motion (temporal contrast)"))
        #expect(!stereoFormatted.contains("nan"))
        #expect(!stereoFormatted.contains("NaN"))
    }

    // MARK: - Synthetic Audio Helpers

    /// Synthesizes a deterministic mono signal combining a steady backing tone with periodic lead bursts.
    private func synthesizeMotionContrastSignal(frameCount: Int, sampleRate: Double) -> [Float] {
        var samples = [Float](repeating: 0.0, count: frameCount)
        for index in 0..<frameCount {
            let t = Double(index) / sampleRate
            let steady = 0.14 * sin(2.0 * Double.pi * 330.0 * t)
            let cyclePos = t.truncatingRemainder(dividingBy: 0.45)
            let burstEnv = cyclePos < 0.08 ? sin(Double.pi * cyclePos / 0.08) : 0.0
            let lead = 0.28 * burstEnv * sin(2.0 * Double.pi * 1_320.0 * t)
            samples[index] = Float(steady + lead)
        }
        return samples
    }

    private func makeTemporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("phaslit-benchmark-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeWAVFile(
        in directory: URL,
        name: String,
        sampleRate: Double,
        channels: [[Float]]
    ) throws -> URL {
        let url = directory.appendingPathComponent(name)
        let channelCount = AVAudioChannelCount(channels.count)
        let frameCount = AVAudioFrameCount(channels.first?.count ?? 0)
        let format = try #require(
            AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: channelCount,
                interleaved: false
            )
        )
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        let floatData = try #require(buffer.floatChannelData)

        for (channelIndex, samples) in channels.enumerated() {
            for frame in 0..<Int(frameCount) {
                floatData[channelIndex][frame] = samples[frame]
            }
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: Int(channelCount),
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        try file.write(from: buffer)
        return url
    }

    /// Synthesizes a deterministic mix of uncorrelated L/R broadband guitars + center vocal + center bass.
    private func synthesizeDoubleTrackMix(frameCount: Int, sampleRate: Double) -> ([Float], [Float]) {
        let guitarL = synthesizeBandlimitedNoise(seed: 0x1111_2222, frameCount: frameCount, rmsTarget: 0.16)
        let guitarR = synthesizeBandlimitedNoise(seed: 0x3333_4444, frameCount: frameCount, rmsTarget: 0.16)

        let centerScale = Float(sqrt(0.5))
        var left = [Float](repeating: 0.0, count: frameCount)
        var right = [Float](repeating: 0.0, count: frameCount)
        for index in 0..<frameCount {
            let t = Double(index) / sampleRate
            let vocal =
                0.08 * sin(2.0 * Double.pi * 440.0 * t)
                + 0.07 * sin(2.0 * Double.pi * 880.0 * t)
                + 0.05 * sin(2.0 * Double.pi * 1_320.0 * t)
            let bass = 0.14 * sin(2.0 * Double.pi * 110.0 * t)
            let center = Float(vocal + bass) * centerScale
            left[index] = guitarL[index] + center
            right[index] = guitarR[index] + center
        }
        return (left, right)
    }

    private func synthesizeBandlimitedNoise(seed: UInt64, frameCount: Int, rmsTarget: Double) -> [Float] {
        var state = seed
        var raw = [Double](repeating: 0.0, count: frameCount)
        var lpState = 0.0
        var hpPrev = 0.0
        var hpState = 0.0
        for index in 0..<frameCount {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let unit = Double((state >> 33) & 0xFFFF_FFFF) / Double(UInt32.max) * 2.0 - 1.0
            hpState = 0.975 * (hpState + unit - hpPrev)
            hpPrev = unit
            lpState += 0.35 * (hpState - lpState)
            raw[index] = lpState
        }
        let rms = sqrt(raw.reduce(0.0) { $0 + $1 * $1 } / Double(max(1, frameCount)))
        let scale = rms > 1e-9 ? Float(rmsTarget / rms) : 0.0
        return raw.map { Float($0) * scale }
    }
}
