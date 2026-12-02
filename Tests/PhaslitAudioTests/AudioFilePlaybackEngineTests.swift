import AVFAudio
import Foundation
import PhaslitDSP
import Testing

@testable import PhaslitAudio

@Suite("AudioFilePlaybackEngine Tests")
struct AudioFilePlaybackEngineTests {
    private static let outputRate = 48_000.0
    private static let latency = DSPConfiguration().fftSize

    private struct Harness {
        let directory: URL
        let store: SpatialParameterStore
        let spectrum: SpatialSpectrumBuffer
        let backend: AVAudioFilePlaybackBackend
        let recorder: AudioFileEventRecorder

        init(parameters: SpatialParameters = SpatialParameters(bypass: true)) throws {
            directory = try TestAudioFile.makeDirectory()
            store = SpatialParameterStore(initial: parameters)
            spectrum = SpatialSpectrumBuffer()
            recorder = AudioFileEventRecorder()
            let dsp = DSPConfiguration()
            let store = store
            let spectrum = spectrum
            backend = AVAudioFilePlaybackBackend(
                dspConfiguration: dsp,
                spectralProcessorFactory: { sampleRate in
                    SpatialIsolationProcessor(
                        parameterStore: store,
                        smoothingFactor: 1.0,
                        spectrumAnalyzer: SpatialSpectrumAnalyzer(
                            fftSize: dsp.fftSize,
                            sampleRate: sampleRate,
                            buffer: spectrum
                        )
                    )
                },
                manualRendering: ManualRenderingConfiguration(
                    sampleRate: AudioFilePlaybackEngineTests.outputRate,
                    maximumFrameCount: 4_096
                )
            )
            let recorder = recorder
            backend.setEventHandler { recorder.record($0) }
        }

        func cleanup() {
            backend.unloadFile()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func steadyRange(fileFrames: Int) -> Range<Int> {
        8_192..<(fileFrames - 2_048)
    }

    // MARK: - Loading & Formats

    @Test("Loads WAV, AIFF and CAF files and reports metadata")
    func loadsSupportedContainers() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let tones = [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 2_000)]

        for container in [TestAudioFile.Container.wav, .aiff, .caf] {
            let url = try TestAudioFile.write(
                in: harness.directory,
                name: "meta-\(container.pathExtension)",
                container: container,
                sampleRate: 44_100,
                duration: 0.5,
                tones: tones
            )
            let metadata = try harness.backend.loadFile(at: url)
            #expect(metadata.url == url)
            #expect(metadata.fileName == url.lastPathComponent)
            #expect(metadata.formatLabel == container.pathExtension.uppercased())
            #expect(metadata.sampleRate == 44_100)
            #expect(metadata.channelCount == 2)
            #expect(metadata.frameCount == 22_050)
            #expect(abs(metadata.duration - 0.5) < 1e-6)
            #expect(harness.backend.state == .stopped(file: metadata))
        }
    }

    @Test("Renders 48 kHz stereo WAV through the full graph")
    func rendersStereoWAV() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 1.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 3_000)]
        )
        _ = try harness.backend.loadFile(at: url)
        try harness.backend.play()
        let result = try harness.backend.renderOffline(frames: 48_000)
        let range = steadyRange(fileFrames: 48_000)

        let leftDB = ToneAnalysis.decibels(
            ToneAnalysis.power(result.left, sampleRate: result.sampleRate, frequencyHz: 1_000, range: range),
            reference: 0.09
        )
        let rightDB = ToneAnalysis.decibels(
            ToneAnalysis.power(result.right, sampleRate: result.sampleRate, frequencyHz: 3_000, range: range),
            reference: 0.09
        )
        #expect(abs(leftDB) < 0.5)
        #expect(abs(rightDB) < 0.5)
        let crosstalk = ToneAnalysis.decibels(
            ToneAnalysis.power(result.left, sampleRate: result.sampleRate, frequencyHz: 3_000, range: range),
            reference: 0.09
        )
        #expect(crosstalk < -40)
    }

    @Test("Bypass reproduces the input delayed by the STFT latency")
    func bypassIsTransparent() throws {
        let harness = try Harness(parameters: SpatialParameters(bypass: true))
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 0.5,
            tones: [TestAudioFile.Tone(frequencyHz: 700), TestAudioFile.Tone(frequencyHz: 2_300)]
        )
        _ = try harness.backend.loadFile(at: url)
        try harness.backend.play()
        let result = try harness.backend.renderOffline(frames: 24_000)

        let sampleRate = Self.outputRate
        var maxError: Float = 0
        for index in 8_192..<20_000 {
            let source = index - Self.latency
            let expectedLeft = 0.3 * Float(sin(2 * Double.pi * 700 * Double(source) / sampleRate))
            let expectedRight = 0.3 * Float(sin(2 * Double.pi * 2_300 * Double(source) / sampleRate))
            maxError = max(maxError, abs(result.left[index] - expectedLeft), abs(result.right[index] - expectedRight))
        }
        #expect(maxError < 5e-3)
    }

    @Test("Upmixes and resamples 44.1 kHz mono to 48 kHz stereo")
    func monoUpmixAndResample() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            sampleRate: 44_100,
            duration: 1.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000, amplitude: 0.5)]
        )
        let metadata = try harness.backend.loadFile(at: url)
        #expect(metadata.channelCount == 1)
        try harness.backend.play()
        let result = try harness.backend.renderOffline(frames: 48_000)
        #expect(result.sampleRate == 48_000)

        let range = 8_192..<44_000
        let leftPower = ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 1_000, range: range)
        let rightPower = ToneAnalysis.power(result.right, sampleRate: 48_000, frequencyHz: 1_000, range: range)
        #expect(leftPower > 0.02)
        #expect(abs(ToneAnalysis.decibels(leftPower, reference: rightPower)) < 0.1)
        let offPower = ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 1_087, range: range)
        #expect(ToneAnalysis.decibels(offPower, reference: leftPower) < -40)
    }

    @Test("Plays files at 22.05 kHz and 96 kHz with the correct pitch")
    func resamplesOtherSampleRates() throws {
        for sampleRate in [22_050.0, 96_000.0] {
            let harness = try Harness()
            defer { harness.cleanup() }
            let url = try TestAudioFile.write(
                in: harness.directory,
                sampleRate: sampleRate,
                duration: 1.0,
                tones: [TestAudioFile.Tone(frequencyHz: 1_500), TestAudioFile.Tone(frequencyHz: 1_500)]
            )
            let metadata = try harness.backend.loadFile(at: url)
            #expect(metadata.sampleRate == sampleRate)
            try harness.backend.play()
            let result = try harness.backend.renderOffline(frames: 48_000)
            let range = 8_192..<44_000
            let onTone = ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 1_500, range: range)
            let offTone = ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 1_000, range: range)
            #expect(onTone > 0.02)
            #expect(ToneAnalysis.decibels(offTone, reference: onTone) < -40)
        }
    }

    @Test("Downmixes a four-channel file with a channel layout")
    func multiChannelFile() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            container: .caf,
            duration: 0.5,
            tones: [
                TestAudioFile.Tone(frequencyHz: 1_000),
                TestAudioFile.Tone(frequencyHz: 1_000),
                TestAudioFile.Tone(frequencyHz: 1_000),
                TestAudioFile.Tone(frequencyHz: 1_000),
            ],
            channelLayoutTag: kAudioChannelLayoutTag_Quadraphonic
        )
        let metadata = try harness.backend.loadFile(at: url)
        #expect(metadata.channelCount == 4)
        try harness.backend.play()
        let result = try harness.backend.renderOffline(frames: 24_000)
        let power = ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 1_000, range: 8_192..<20_000)
        #expect(power > 0.001)
    }

    // MARK: - DSP End-to-End

    @Test("Isolate Left keeps the left-panned tone and attenuates the right-panned tone")
    func isolateLeft() throws {
        let harness = try Harness(parameters: SpatialParameters(pan: -1, width: 0.3, mode: .isolate))
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 1.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 3_000)]
        )
        _ = try harness.backend.loadFile(at: url)
        try harness.backend.play()
        let result = try harness.backend.renderOffline(frames: 48_000)
        let range = steadyRange(fileFrames: 48_000)

        let kept = ToneAnalysis.decibels(
            ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 1_000, range: range),
            reference: 0.09
        )
        let removed = ToneAnalysis.decibels(
            ToneAnalysis.power(result.right, sampleRate: 48_000, frequencyHz: 3_000, range: range),
            reference: 0.09
        )
        #expect(abs(kept) < 0.5)
        #expect(removed < -25)
    }

    @Test("Cut Center attenuates the centered tone and keeps the left tone")
    func cutCenter() throws {
        let harness = try Harness(parameters: SpatialParameters(pan: 0, width: 0.3, mode: .cut))
        defer { harness.cleanup() }
        // Left channel carries 500 Hz (hard left) plus nothing else; both channels carry 2 kHz (center).
        let url = try TestAudioFile.writeMixed(in: harness.directory, duration: 1.0)
        _ = try harness.backend.loadFile(at: url)
        try harness.backend.play()
        let result = try harness.backend.renderOffline(frames: 48_000)
        let range = steadyRange(fileFrames: 48_000)

        let centerDB = ToneAnalysis.decibels(
            ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 2_000, range: range),
            reference: 0.0225
        )
        let leftDB = ToneAnalysis.decibels(
            ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 500, range: range),
            reference: 0.0225
        )
        #expect(centerDB < -25)
        #expect(abs(leftDB) < 0.5)
    }

    @Test("Mono monitor outputs identical left and right channels")
    func monoMonitor() throws {
        let harness = try Harness(parameters: SpatialParameters(pan: -1, width: 0.3, monoMonitor: true))
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 0.5,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 3_000)]
        )
        _ = try harness.backend.loadFile(at: url)
        try harness.backend.play()
        let result = try harness.backend.renderOffline(frames: 24_000)

        var maxDifference: Float = 0
        for index in 8_192..<20_000 {
            maxDifference = max(maxDifference, abs(result.left[index] - result.right[index]))
        }
        #expect(maxDifference < 1e-4)
        #expect(ToneAnalysis.peak(result.left, range: 8_192..<20_000) > 0.05)
    }

    @Test("HPF and LPF attenuate out-of-band tones after 44.1 kHz resampling")
    func bandLimitingAfterResampling() throws {
        let harness = try Harness(
            parameters: SpatialParameters(
                pan: 0,
                width: SpatialParameters.widthRange.upperBound,
                mode: .isolate,
                hpfEnabled: true,
                hpfFrequencyHz: 2_000,
                lpfEnabled: true,
                lpfFrequencyHz: 6_000
            )
        )
        defer { harness.cleanup() }
        let url = try TestAudioFile.writeCenteredTones(
            in: harness.directory,
            sampleRate: 44_100,
            frequencies: [250, 3_500, 14_000],
            duration: 1.0
        )
        _ = try harness.backend.loadFile(at: url)
        try harness.backend.play()
        let result = try harness.backend.renderOffline(frames: 48_000)
        let range = 8_192..<44_000

        let low = ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 250, range: range)
        let mid = ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 3_500, range: range)
        let high = ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 14_000, range: range)
        #expect(ToneAnalysis.decibels(low, reference: mid) < -20)
        #expect(ToneAnalysis.decibels(high, reference: mid) < -20)
        #expect(mid > 0.001)
    }

    @Test("Spectrum buffer receives non-silent frames while a consumer is active")
    func spectrumBufferReceivesFrames() throws {
        let harness = try Harness(parameters: SpatialParameters(pan: 0, width: 0.5))
        defer { harness.cleanup() }
        harness.spectrum.setConsumerActive(true)
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 0.5,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        _ = try harness.backend.loadFile(at: url)
        try harness.backend.play()
        _ = try harness.backend.renderOffline(frames: 16_384)
        let snapshot = harness.spectrum.latestSnapshot()
        #expect(!snapshot.isSilent)
        #expect(snapshot.frameSequence > 0)
    }

    // MARK: - Transport

    @Test("Reports current time while rendering and keeps it while paused")
    func pauseAndResume() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 3.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let metadata = try harness.backend.loadFile(at: url)
        #expect(harness.backend.currentTime == 0)

        try harness.backend.play()
        #expect(harness.backend.state.isPlaying)
        _ = try harness.backend.renderOffline(frames: 24_000)
        // Player node leads rendered output by the downstream mixer/STFT buffering (~55 ms).
        #expect(abs(harness.backend.currentTime - 0.5) < 0.15)

        harness.backend.pause()
        #expect(harness.backend.state == .paused(file: metadata))
        let pausedTime = harness.backend.currentTime
        #expect(abs(pausedTime - 0.5) < 0.15)
        #expect(harness.backend.currentTime == pausedTime)

        try harness.backend.play()
        #expect(harness.backend.state.isPlaying)
        _ = try harness.backend.renderOffline(frames: 24_000)
        #expect(abs(harness.backend.currentTime - (pausedTime + 0.5)) < 0.15)
    }

    @Test("Seeking while playing continues from the target position")
    func seekWhilePlaying() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 4.0,
            tones: [
                TestAudioFile.Tone(frequencyHz: 1_000, secondFrequencyHz: 3_000, switchAtSeconds: 2.0),
                TestAudioFile.Tone(frequencyHz: 1_000, secondFrequencyHz: 3_000, switchAtSeconds: 2.0),
            ]
        )
        _ = try harness.backend.loadFile(at: url)
        try harness.backend.play()
        _ = try harness.backend.renderOffline(frames: 4_800)

        try harness.backend.seek(to: 3.0)
        #expect(harness.backend.state.isPlaying)
        let result = try harness.backend.renderOffline(frames: 24_000)
        let range = 8_192..<22_000
        let high = ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 3_000, range: range)
        let low = ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 1_000, range: range)
        #expect(high > 0.05)
        #expect(ToneAnalysis.decibels(low, reference: high) < -40)
        #expect(abs(harness.backend.currentTime - 3.5) < 0.15)
    }

    @Test("Seeking while paused or stopped moves the position without starting playback")
    func seekWhilePausedAndStopped() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 4.0,
            tones: [
                TestAudioFile.Tone(frequencyHz: 1_000, secondFrequencyHz: 3_000, switchAtSeconds: 2.0),
                TestAudioFile.Tone(frequencyHz: 1_000, secondFrequencyHz: 3_000, switchAtSeconds: 2.0),
            ]
        )
        let metadata = try harness.backend.loadFile(at: url)

        try harness.backend.seek(to: 1.0)
        #expect(harness.backend.state == .stopped(file: metadata))
        #expect(abs(harness.backend.currentTime - 1.0) < 1e-6)

        try harness.backend.play()
        _ = try harness.backend.renderOffline(frames: 4_800)
        harness.backend.pause()
        try harness.backend.seek(to: 3.0)
        #expect(harness.backend.state == .paused(file: metadata))
        #expect(abs(harness.backend.currentTime - 3.0) < 1e-6)

        try harness.backend.play()
        let result = try harness.backend.renderOffline(frames: 24_000)
        let range = 8_192..<22_000
        let high = ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 3_000, range: range)
        let low = ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 1_000, range: range)
        #expect(high > 0.05)
        #expect(ToneAnalysis.decibels(low, reference: high) < -40)
    }

    @Test("Seek clamps to the file bounds")
    func seekClamps() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 2.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let metadata = try harness.backend.loadFile(at: url)
        try harness.backend.seek(to: -5)
        #expect(harness.backend.currentTime == 0)
        try harness.backend.seek(to: 100)
        #expect(abs(harness.backend.currentTime - metadata.duration) < 1e-6)
        #expect(throws: AudioFilePlaybackError.self) {
            try harness.backend.seek(to: .nan)
        }
    }

    @Test("Seeking past the end while playing finishes playback")
    func seekToEndFinishes() async throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 1.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let metadata = try harness.backend.loadFile(at: url)
        try harness.backend.play()
        _ = try harness.backend.renderOffline(frames: 4_800)
        try harness.backend.seek(to: 10)
        #expect(harness.backend.state == .stopped(file: metadata))
        #expect(harness.recorder.finishedCount == 1)
        #expect(harness.backend.currentTime == 0)
    }

    @Test("Stop rewinds to the start and keeps the file loaded")
    func stopRewinds() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 2.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let metadata = try harness.backend.loadFile(at: url)
        try harness.backend.play()
        _ = try harness.backend.renderOffline(frames: 24_000)
        harness.backend.stop()
        #expect(harness.backend.state == .stopped(file: metadata))
        #expect(harness.backend.currentTime == 0)

        try harness.backend.play()
        let result = try harness.backend.renderOffline(frames: 16_384)
        #expect(ToneAnalysis.peak(result.left, range: 8_192..<16_000) > 0.05)
    }

    @Test("Natural end of file emits playbackFinished once and rewinds")
    func naturalCompletion() async throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 0.3,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let metadata = try harness.backend.loadFile(at: url)
        try harness.backend.play()
        _ = try harness.backend.renderOffline(frames: 24_000)

        let finished = await waitUntil { harness.recorder.finishedCount >= 1 }
        #expect(finished)
        #expect(harness.backend.state == .stopped(file: metadata))
        #expect(harness.backend.currentTime == 0)
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(harness.recorder.finishedCount == 1)
        #expect(harness.recorder.events.contains(.playbackFinished(file: metadata)))
    }

    @Test("Stale completion callbacks after stop are ignored")
    func staleCompletionIgnored() async throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 1.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        _ = try harness.backend.loadFile(at: url)
        try harness.backend.play()
        _ = try harness.backend.renderOffline(frames: 4_800)
        harness.backend.stop()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(harness.recorder.finishedCount == 0)
    }

    @Test("releasePlaybackResources keeps the file loaded and playback can restart")
    func releaseKeepsFile() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 3.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let metadata = try harness.backend.loadFile(at: url)
        try harness.backend.play()
        _ = try harness.backend.renderOffline(frames: 24_000)

        harness.backend.releasePlaybackResources()
        #expect(harness.backend.state == .stopped(file: metadata))
        #expect(throws: AudioFilePlaybackError.self) {
            _ = try harness.backend.renderOffline(frames: 512)
        }
        #expect(abs(harness.backend.currentTime - 0.5) < 0.15)

        harness.backend.releasePlaybackResources()
        #expect(harness.backend.state == .stopped(file: metadata))

        try harness.backend.play()
        let result = try harness.backend.renderOffline(frames: 16_384)
        #expect(ToneAnalysis.peak(result.left, range: 8_192..<16_000) > 0.05)
    }

    @Test("unloadFile returns to idle and rejects playback")
    func unloadReturnsToIdle() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        _ = try harness.backend.loadFile(at: url)
        try harness.backend.play()
        harness.backend.unloadFile()
        #expect(harness.backend.state == .idle)
        #expect(harness.backend.currentTime == 0)
        #expect(throws: AudioFilePlaybackError.noFileLoaded) {
            try harness.backend.play()
        }
        #expect(throws: AudioFilePlaybackError.noFileLoaded) {
            try harness.backend.seek(to: 1)
        }
    }

    @Test("Emits state change events for load, play, pause and stop")
    func emitsStateEvents() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let metadata = try harness.backend.loadFile(at: url)
        try harness.backend.play()
        harness.backend.pause()
        harness.backend.stop()
        #expect(
            harness.recorder.events == [
                .stateChanged(.stopped(file: metadata)),
                .stateChanged(.playing(file: metadata, outputDevice: nil)),
                .stateChanged(.paused(file: metadata)),
                .stateChanged(.stopped(file: metadata)),
            ]
        )
    }

    @Test("Loading a new file replaces the previous one")
    func loadReplacesFile() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let first = try TestAudioFile.write(
            in: harness.directory,
            name: "first",
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let second = try TestAudioFile.write(
            in: harness.directory,
            name: "second",
            duration: 0.5,
            tones: [TestAudioFile.Tone(frequencyHz: 2_000), TestAudioFile.Tone(frequencyHz: 2_000)]
        )
        _ = try harness.backend.loadFile(at: first)
        try harness.backend.play()
        let metadata = try harness.backend.loadFile(at: second)
        #expect(harness.backend.state == .stopped(file: metadata))
        #expect(metadata.fileName == "second.wav")
        try harness.backend.play()
        let result = try harness.backend.renderOffline(frames: 16_384)
        let range = 8_192..<16_000
        let power = ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 2_000, range: range)
        #expect(power > 0.05)
    }

    // MARK: - Errors

    @Test("Rejects missing, directory, empty, corrupted and zero-length files")
    func loadErrors() throws {
        let harness = try Harness()
        defer { harness.cleanup() }

        let missing = harness.directory.appendingPathComponent("missing.wav")
        #expect(throws: AudioFilePlaybackError.fileNotFound(fileName: "missing.wav")) {
            _ = try harness.backend.loadFile(at: missing)
        }

        #expect(throws: AudioFilePlaybackError.self) {
            _ = try harness.backend.loadFile(at: harness.directory)
        }

        let empty = harness.directory.appendingPathComponent("empty.wav")
        FileManager.default.createFile(atPath: empty.path, contents: Data())
        #expect(throws: AudioFilePlaybackError.emptyAudioFile(fileName: "empty.wav")) {
            _ = try harness.backend.loadFile(at: empty)
        }

        let corrupted = harness.directory.appendingPathComponent("corrupted.wav")
        try Data("this is definitely not audio".utf8).write(to: corrupted)
        #expect(throws: AudioFilePlaybackError.self) {
            _ = try harness.backend.loadFile(at: corrupted)
        }

        let textFile = harness.directory.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: textFile)
        #expect(throws: AudioFilePlaybackError.self) {
            _ = try harness.backend.loadFile(at: textFile)
        }

        let zeroLength = try TestAudioFile.write(
            in: harness.directory,
            name: "zero",
            duration: 0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        #expect(throws: AudioFilePlaybackError.emptyAudioFile(fileName: "zero.wav")) {
            _ = try harness.backend.loadFile(at: zeroLength)
        }
        #expect(harness.backend.state == .idle)
    }

    @Test("A failed load keeps the previously loaded file")
    func failedLoadKeepsPreviousFile() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let metadata = try harness.backend.loadFile(at: url)
        try harness.backend.play()
        _ = try harness.backend.renderOffline(frames: 4_800)

        #expect(throws: AudioFilePlaybackError.self) {
            _ = try harness.backend.loadFile(at: harness.directory.appendingPathComponent("nope.wav"))
        }
        #expect(harness.backend.state.isPlaying)
        #expect(harness.backend.state.loadedFile == metadata)
        _ = try harness.backend.renderOffline(frames: 4_800)
    }

    @Test("Play and seek without a loaded file throw noFileLoaded")
    func operationsWithoutFile() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        #expect(throws: AudioFilePlaybackError.noFileLoaded) {
            try harness.backend.play()
        }
        #expect(throws: AudioFilePlaybackError.noFileLoaded) {
            try harness.backend.seek(to: 1)
        }
        harness.backend.pause()
        harness.backend.stop()
        harness.backend.releasePlaybackResources()
        #expect(harness.backend.state == .idle)
        #expect(harness.recorder.events.isEmpty)
    }

    @Test("Error descriptions are localized and wrap preserves playback errors")
    func errorDescriptions() {
        let errors: [AudioFilePlaybackError] = [
            .fileNotFound(fileName: "a.wav"),
            .unsupportedFormat(fileName: "a.txt", reason: "x"),
            .emptyAudioFile(fileName: "a.wav"),
            .invalidAudioFormat(description: "0 Hz"),
            .noFileLoaded,
            .engineSetupFailed(description: "x"),
            .playbackStartFailed(description: "x"),
            .seekFailed(description: "x"),
        ]
        for error in errors {
            #expect(error.errorDescription?.isEmpty == false)
            #expect(error.recoverySuggestion?.isEmpty == false)
            #expect(AudioFilePlaybackError.wrap(error) == error)
        }
        let wrapped = AudioFilePlaybackError.wrap(CocoaError(.fileNoSuchFile))
        #expect(wrapped == .engineSetupFailed(description: CocoaError(.fileNoSuchFile).localizedDescription))
    }

    @Test("Metadata format label falls back to AUDIO without extension")
    func formatLabelFallback() {
        #expect(AudioFileMetadata.formatLabel(for: URL(fileURLWithPath: "/tmp/song.flac")) == "FLAC")
        #expect(AudioFileMetadata.formatLabel(for: URL(fileURLWithPath: "/tmp/song")) == "AUDIO")
    }

    @Test("Engine wrapper forwards to the backend and unloads on deinit")
    func engineWrapper() throws {
        let backend = MockFilePlaybackBackend()
        do {
            let engine = AudioFilePlaybackEngine(backend: backend)
            #expect(engine.state == .idle)
            #expect(engine.loadedFile == nil)
            #expect(engine.duration == 0)

            let metadata = try engine.loadFile(at: URL(fileURLWithPath: "/tmp/a.wav"))
            #expect(engine.loadedFile == metadata)
            #expect(engine.duration == metadata.duration)

            try engine.play()
            #expect(engine.state.isPlaying)
            engine.pause()
            #expect(engine.state.isPaused)
            try engine.seek(to: 2)
            #expect(engine.currentTime == 2)
            engine.stop()
            #expect(backend.stopCount == 1)
            engine.releasePlaybackResources()
            #expect(backend.releaseCount == 1)
        }
        #expect(backend.unloadCount == 1)
        #expect(!backend.hasEventHandler)
    }

    @Test("Playback state helpers")
    func stateHelpers() {
        let metadata = MockFilePlaybackBackend.makeMetadata()
        #expect(AudioFilePlaybackState.idle.loadedFile == nil)
        #expect(!AudioFilePlaybackState.idle.isPlaying)
        #expect(AudioFilePlaybackState.stopped(file: metadata).loadedFile == metadata)
        #expect(AudioFilePlaybackState.playing(file: metadata, outputDevice: nil).isPlaying)
        #expect(AudioFilePlaybackState.playing(file: metadata, outputDevice: nil).isActive)
        #expect(AudioFilePlaybackState.paused(file: metadata).isPaused)
        #expect(!AudioFilePlaybackState.paused(file: metadata).isActive)
    }

    @Test("Reset handle increments the atomic generation")
    func resetHandleGeneration() {
        let (_, handle) = SpatialIsolationAudioUnit.makeEffectNode(
            dspConfiguration: DSPConfiguration(),
            spectralProcessorFactory: { _ in nil }
        )
        #expect(handle.requestedGeneration == 0)
        handle.requestReset()
        handle.requestReset()
        #expect(handle.requestedGeneration == 2)
    }
}

extension TestAudioFile {
    /// Left: 500 Hz (hard left) + 2 kHz (center); Right: 2 kHz (center).
    static func writeMixed(in directory: URL, duration: Double) throws -> URL {
        let sampleRate = 48_000.0
        let frames = Int(duration * sampleRate)
        let url = directory.appendingPathComponent("mixed.wav")
        guard
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 2,
                interleaved: false
            ),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
            let channels = buffer.floatChannelData
        else {
            throw AudioFilePlaybackError.invalidAudioFormat(description: "test buffer")
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        for frame in 0..<frames {
            let time = Double(frame) / sampleRate
            let center = 0.15 * Float(sin(2 * Double.pi * 2_000 * time))
            let left = 0.15 * Float(sin(2 * Double.pi * 500 * time))
            channels[0][frame] = center + left
            channels[1][frame] = center
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        return url
    }

    /// Stereo file where every frequency is panned to the center at the given amplitude.
    static func writeCenteredTones(
        in directory: URL,
        sampleRate: Double,
        frequencies: [Double],
        duration: Double
    ) throws -> URL {
        let frames = Int(duration * sampleRate)
        let url = directory.appendingPathComponent("centered.wav")
        guard
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 2,
                interleaved: false
            ),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
            let channels = buffer.floatChannelData
        else {
            throw AudioFilePlaybackError.invalidAudioFormat(description: "test buffer")
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        let amplitude = 0.8 / Float(frequencies.count)
        for frame in 0..<frames {
            let time = Double(frame) / sampleRate
            var sample: Float = 0
            for frequency in frequencies {
                sample += amplitude * Float(sin(2 * Double.pi * frequency * time))
            }
            channels[0][frame] = sample
            channels[1][frame] = sample
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        return url
    }
}
