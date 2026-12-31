import AVFAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitLocalization
import Testing

@testable import PhaslitFilePlayback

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

        init(
            parameters: SpatialParameters = SpatialParameters(bypass: true),
            maxBufferedLoopDuration: TimeInterval = AVAudioFilePlaybackBackend.defaultMaxBufferedLoopDuration
        ) throws {
            directory = try TestAudioFile.makeDirectory()
            store = SpatialParameterStore(initial: parameters)
            spectrum = SpatialSpectrumBuffer()
            recorder = AudioFileEventRecorder()
            let dsp = DSPConfiguration()
            let store = store
            let spectrum = spectrum
            backend = AVAudioFilePlaybackBackend(
                dspConfiguration: dsp,
                configuredSpectralProcessorFactory: { configuration, sampleRate in
                    SpatialIsolationProcessor(
                        parameterStore: store,
                        smoothingFactor: 1.0,
                        spectrumAnalyzer: SpatialSpectrumAnalyzer(
                            fftSize: configuration.fftSize,
                            sampleRate: sampleRate,
                            buffer: spectrum
                        ),
                        fftSize: configuration.fftSize
                    )
                },
                manualRendering: ManualRenderingConfiguration(
                    sampleRate: AudioFilePlaybackEngineTests.outputRate,
                    maximumFrameCount: 4_096
                ),
                maxBufferedLoopDuration: maxBufferedLoopDuration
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
    func errorDescriptions() throws {
        let errorsWithExpectedTokens: [(AudioFilePlaybackError, [String])] = [
            (.fileNotFound(fileName: "a.wav"), ["a.wav"]),
            (.unsupportedFormat(fileName: "a.txt", reason: "reason-detail"), ["a.txt", "reason-detail"]),
            (.emptyAudioFile(fileName: "a.wav"), ["a.wav"]),
            (.invalidAudioFormat(description: "0 Hz"), ["0 Hz"]),
            (.noFileLoaded, []),
            (.engineSetupFailed(description: "setup-err"), ["setup-err"]),
            (.playbackStartFailed(description: "start-err"), ["start-err"]),
            (.seekFailed(description: "seek-err"), ["seek-err"]),
        ]
        for language in [PhaslitLanguage.en, .ja] {
            try PhaslitL10n.withLanguage(language) {
                for (error, expectedTokens) in errorsWithExpectedTokens {
                    let description = try #require(error.errorDescription)
                    #expect(!description.isEmpty)
                    #expect(error.recoverySuggestion?.isEmpty == false)
                    for token in expectedTokens {
                        #expect(
                            description.contains(token),
                            "Expected '\(token)' in '\(description)' [\(language.rawValue)]"
                        )
                    }
                    #expect(AudioFilePlaybackError.wrap(error) == error)
                }
            }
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
            #expect(engine.outputDeviceSelection == .systemDefault)
            #expect(engine.activeOutputDevice == nil)
            engine.setOutputDeviceSelection(.device(uid: "usb-dac-01"))
            #expect(engine.outputDeviceSelection == .device(uid: "usb-dac-01"))
            #expect(backend.recordedOutputDeviceSelections == [.device(uid: "usb-dac-01")])
            engine.setPlaybackRate(0.75)
            #expect(engine.playbackRate == 0.75)
            #expect(engine.isPitchTransposeEnabled == false)
            engine.setPitchTransposeEnabled(true)
            #expect(engine.isPitchTransposeEnabled == true)
            #expect(backend.recordedTransposeEnabled == [true])
            engine.setPitchTranspose(PitchTranspose(semitones: -3))
            #expect(engine.pitchTranspose == PitchTranspose(semitones: -3))
            #expect(backend.recordedTransposes == [PitchTranspose(semitones: -3)])
            let range = try AudioFileLoopRange(start: 1, end: 5, fileDuration: metadata.duration)
            try engine.setLoopRange(range)
            #expect(engine.loopRange == range)
            try engine.setLoopRange(nil)
            #expect(engine.loopRange == nil)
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

    @Test("Reset handle increments both reset and de-click atomic generations")
    func resetHandleGeneration() {
        let (_, handle) = SpatialIsolationAudioUnit.makeEffectNode(
            dspConfiguration: DSPConfiguration(),
            spectralProcessorFactory: { _ in nil }
        )
        #expect(handle.requestedGeneration == 0)
        #expect(handle.requestedDeclickGeneration == 0)
        handle.requestReset()
        handle.requestReset()
        handle.requestDeclick()
        #expect(handle.requestedGeneration == 2)
        #expect(handle.requestedDeclickGeneration == 1)
    }

    // MARK: - Playback Speed & A-B Loop Logic

    @Test("Playback speed clamps out-of-range and non-finite values and snaps steps cleanly")
    func playbackSpeedClampingAndStepping() {
        #expect(AudioFilePlaybackSpeed.clamped(0.1) == AudioFilePlaybackSpeed.minRate)
        #expect(AudioFilePlaybackSpeed.clamped(-1.5) == AudioFilePlaybackSpeed.minRate)
        #expect(AudioFilePlaybackSpeed.clamped(2.0) == AudioFilePlaybackSpeed.maxRate)
        #expect(AudioFilePlaybackSpeed.clamped(.nan) == AudioFilePlaybackSpeed.defaultRate)
        #expect(AudioFilePlaybackSpeed.clamped(.infinity) == AudioFilePlaybackSpeed.defaultRate)
        #expect(AudioFilePlaybackSpeed.clamped(-.infinity) == AudioFilePlaybackSpeed.defaultRate)
        #expect(AudioFilePlaybackSpeed.clamped(0.75) == 0.75)
        #expect(AudioFilePlaybackSpeed.clamped(1.00001) == 1.0)
        #expect(AudioFilePlaybackSpeed.isDefault(1.0))
        #expect(!AudioFilePlaybackSpeed.isDefault(0.95))
        #expect(!AudioFilePlaybackSpeed.isDefault(1.05))

        #expect(abs(AudioFilePlaybackSpeed.stepped(1.0, by: -0.05) - 0.95) < 1e-6)
        #expect(abs(AudioFilePlaybackSpeed.stepped(0.95, by: 0.05) - 1.0) < 1e-6)
        #expect(AudioFilePlaybackSpeed.stepped(0.5, by: -0.05) == 0.5)
        #expect(AudioFilePlaybackSpeed.stepped(1.5, by: 0.05) == 1.5)
        #expect(AudioFilePlaybackSpeed.stepped(0.8, by: .nan) == 0.8)
    }

    @Test("AudioFileLoopRange validates bounds, ordering (A < B), minimum duration, and finiteness")
    func loopRangeValidation() throws {
        let valid = try AudioFileLoopRange(start: 1.0, end: 3.5, fileDuration: 10.0)
        #expect(valid.start == 1.0)
        #expect(valid.end == 3.5)
        #expect(abs(valid.duration - 2.5) < 1e-9)

        #expect(throws: AudioFileLoopError.invertedRange(start: 3.0, end: 3.0)) {
            _ = try AudioFileLoopRange(start: 3.0, end: 3.0, fileDuration: 10.0)
        }
        #expect(throws: AudioFileLoopError.invertedRange(start: 4.0, end: 2.0)) {
            _ = try AudioFileLoopRange(start: 4.0, end: 2.0, fileDuration: 10.0)
        }
        #expect(throws: AudioFileLoopError.self) {
            _ = try AudioFileLoopRange(start: 1.0, end: 1.01, fileDuration: 10.0)
        }
        #expect(throws: AudioFileLoopError.outOfBounds(start: -0.5, end: 2.0, duration: 10.0)) {
            _ = try AudioFileLoopRange(start: -0.5, end: 2.0, fileDuration: 10.0)
        }
        #expect(throws: AudioFileLoopError.outOfBounds(start: 2.0, end: 12.0, duration: 10.0)) {
            _ = try AudioFileLoopRange(start: 2.0, end: 12.0, fileDuration: 10.0)
        }
        #expect(throws: AudioFileLoopError.nonFiniteTime) {
            _ = try AudioFileLoopRange(start: .nan, end: 2.0, fileDuration: 10.0)
        }
        #expect(throws: AudioFileLoopError.nonFiniteTime) {
            _ = try AudioFileLoopRange(start: 0.0, end: 1.0, fileDuration: 0.0)
        }

        let loopErrorsWithExpectedTokens: [(AudioFileLoopError, [String])] = [
            (.nonFiniteTime, []),
            (.outOfBounds(start: 0, end: 5, duration: 3), []),
            (.invertedRange(start: 3, end: 1), []),
            (.rangeTooShort(duration: 0.01, minimumDuration: 0.05), ["0.05"]),
            (.incompleteEndpoints, []),
        ]
        for language in [PhaslitLanguage.en, .ja] {
            try PhaslitL10n.withLanguage(language) {
                var seenLoopDescriptions: Set<String> = []
                for (loopError, expectedTokens) in loopErrorsWithExpectedTokens {
                    let description = try #require(loopError.errorDescription)
                    #expect(!description.isEmpty)
                    #expect(loopError.recoverySuggestion?.isEmpty == false)
                    for token in expectedTokens {
                        #expect(
                            description.contains(token),
                            "Expected '\(token)' in '\(description)' [\(language.rawValue)]"
                        )
                    }
                    #expect(AudioFilePlaybackError.wrap(loopError) == .invalidLoopRange(loopError))
                    seenLoopDescriptions.insert(description)
                }
                #expect(seenLoopDescriptions.count == loopErrorsWithExpectedTokens.count)
            }
        }
    }

    @Test("AudioFileLoopState manages setting, auto-enabling, nudging, validation, and clearing")
    func loopStateTransitions() throws {
        var state = AudioFileLoopState()
        #expect(!state.hasAnyPoint)
        #expect(state.activeRange(fileDuration: 10.0) == nil)
        #expect(throws: AudioFileLoopError.incompleteEndpoints) {
            try state.setEnabled(true, fileDuration: 10.0)
        }

        // Setting A alone keeps loop disabled until B is set.
        try state.setPointA(2.0, fileDuration: 10.0)
        #expect(state.pointA == 2.0)
        #expect(state.pointB == nil)
        #expect(!state.isEnabled)
        #expect(state.hasAnyPoint)

        // Setting B <= A fails and leaves state untouched.
        #expect(throws: AudioFileLoopError.invertedRange(start: 2.0, end: 1.5)) {
            try state.setPointB(1.5, fileDuration: 10.0)
        }
        #expect(state.pointB == nil)
        #expect(!state.isEnabled)

        // Setting valid B > A automatically enables looping.
        try state.setPointB(4.0, fileDuration: 10.0)
        #expect(state.isEnabled)
        #expect(state.activeRange(fileDuration: 10.0)?.start == 2.0)
        #expect(state.activeRange(fileDuration: 10.0)?.end == 4.0)

        // Nudging A/B clamps safely against opposite endpoint and track bounds.
        try state.nudgePointA(by: 10.0, fileDuration: 10.0)
        #expect(abs((state.pointA ?? 0) - (4.0 - AudioFileLoopRange.minimumDuration)) < 1e-6)
        try state.nudgePointA(by: -10.0, fileDuration: 10.0)
        #expect(state.pointA == 0.0)
        try state.nudgePointB(by: 20.0, fileDuration: 10.0)
        #expect(state.pointB == 10.0)
        try state.nudgePointB(by: -20.0, fileDuration: 10.0)
        #expect(abs((state.pointB ?? 0) - AudioFileLoopRange.minimumDuration) < 1e-6)

        // Moving A past the old B clears B and disables looping for marking a new phrase.
        try state.setPointB(3.0, fileDuration: 10.0)
        #expect(state.isEnabled)
        try state.setPointA(5.0, fileDuration: 10.0)
        #expect(state.pointA == 5.0)
        #expect(state.pointB == nil)
        #expect(!state.isEnabled)

        state.clear()
        #expect(state == AudioFileLoopState())
    }

    @Test("AudioFileLoopTimeline wraps monotonic elapsed frames across pre-roll and loop cycles")
    func loopTimelineWrapping() throws {
        let range = try AudioFileLoopRange(start: 1.0, end: 2.0, fileDuration: 5.0)
        let loop = try #require(
            AudioFileLoopTimeline.resolveLoopFrames(range: range, sampleRate: 1_000, fileLength: 5_000))
        #expect(loop == AudioFileLoopFrames(startFrame: 1_000, endFrame: 2_000))

        // No loop -> linear clamp.
        #expect(
            AudioFileLoopTimeline.playbackFrame(
                scheduledStartFrame: 500, elapsedFrames: 200, fileLength: 5_000, loop: nil) == 700)
        #expect(
            AudioFileLoopTimeline.playbackFrame(
                scheduledStartFrame: 4_500, elapsedFrames: 900, fileLength: 5_000, loop: nil) == 5_000)

        // Starting at A -> wraps modulo loop length.
        #expect(
            AudioFileLoopTimeline.playbackFrame(
                scheduledStartFrame: 1_000, elapsedFrames: 0, fileLength: 5_000, loop: loop) == 1_000)
        #expect(
            AudioFileLoopTimeline.playbackFrame(
                scheduledStartFrame: 1_000, elapsedFrames: 999, fileLength: 5_000, loop: loop) == 1_999)
        #expect(
            AudioFileLoopTimeline.playbackFrame(
                scheduledStartFrame: 1_000, elapsedFrames: 1_000, fileLength: 5_000, loop: loop) == 1_000)
        #expect(
            AudioFileLoopTimeline.playbackFrame(
                scheduledStartFrame: 1_000, elapsedFrames: 3_250, fileLength: 5_000, loop: loop) == 1_250)

        // Pre-roll before A -> plays linearly through B, then wraps to A.
        #expect(
            AudioFileLoopTimeline.playbackFrame(
                scheduledStartFrame: 400, elapsedFrames: 500, fileLength: 5_000, loop: loop) == 900)
        #expect(
            AudioFileLoopTimeline.playbackFrame(
                scheduledStartFrame: 400, elapsedFrames: 1_599, fileLength: 5_000, loop: loop) == 1_999)
        #expect(
            AudioFileLoopTimeline.playbackFrame(
                scheduledStartFrame: 400, elapsedFrames: 1_600, fileLength: 5_000, loop: loop) == 1_000)
        #expect(
            AudioFileLoopTimeline.playbackFrame(
                scheduledStartFrame: 400, elapsedFrames: 2_750, fileLength: 5_000, loop: loop) == 1_150)

        // Starting mid-loop -> plays to B, then wraps to A.
        #expect(
            AudioFileLoopTimeline.playbackFrame(
                scheduledStartFrame: 1_500, elapsedFrames: 499, fileLength: 5_000, loop: loop) == 1_999)
        #expect(
            AudioFileLoopTimeline.playbackFrame(
                scheduledStartFrame: 1_500, elapsedFrames: 500, fileLength: 5_000, loop: loop) == 1_000)
    }

    @Test("Micro-fade tapers buffer edges smoothly without altering the center")
    func microFadeTapersEdges() throws {
        let format = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)
        )
        let frameCount: AVAudioFrameCount = 1_000
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        let channels = try #require(buffer.floatChannelData)
        for index in 0..<Int(frameCount) {
            channels[0][index] = 1.0
            channels[1][index] = -1.0
        }

        let fadeCount = AudioFileLoopTimeline.fadeFrameCount(segmentLength: 1_000, sampleRate: 48_000)
        #expect(fadeCount == 240)
        AudioFileLoopTimeline.applyMicroFade(to: buffer, fadeInFrames: fadeCount, fadeOutFrames: fadeCount)

        // Endpoints smoothly taper toward zero while the untouched center remains at unity.
        #expect(abs(channels[0][0]) < 0.01)
        #expect(abs(channels[0][Int(frameCount) - 1]) < 0.01)
        #expect(abs(channels[1][0]) < 0.01)
        #expect(abs(channels[1][Int(frameCount) - 1]) < 0.01)
        #expect(abs(channels[0][500] - 1.0) < 1e-6)
        #expect(abs(channels[1][500] + 1.0) < 1e-6)
    }

    // MARK: - Time-Stretch & A-B Loop End-to-End Rendering

    @Test("Variable playback speed (0.5x and 1.5x) preserves pitch and scales playback progression")
    func variableSpeedPreservesPitch() throws {
        for rate in [Float(0.5), Float(1.5)] {
            let harness = try Harness()
            defer { harness.cleanup() }
            let url = try TestAudioFile.write(
                in: harness.directory,
                name: "speed-\(rate)",
                duration: 3.0,
                tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
            )
            _ = try harness.backend.loadFile(at: url)
            harness.backend.setPlaybackRate(rate)
            #expect(harness.backend.playbackRate == rate)

            try harness.backend.play()
            let result = try harness.backend.renderOffline(frames: 48_000)
            let range = 12_000..<42_000

            // Pitch must remain near 1 kHz rather than shifting to 500 Hz (0.5x) or 1500 Hz (1.5x).
            let originalPitchPower = ToneAnalysis.power(
                result.left,
                sampleRate: 48_000,
                frequencyHz: 1_000,
                range: range
            )
            let shiftedPitchPower = ToneAnalysis.power(
                result.left,
                sampleRate: 48_000,
                frequencyHz: 1_000 * Double(rate),
                range: range
            )
            #expect(originalPitchPower > 0.01)
            #expect(ToneAnalysis.decibels(shiftedPitchPower, reference: originalPitchPower) < -20)

            // Source file position advances proportionally to playback rate (allowing time-pitch buffer lead).
            let expectedSourceTime = 1.0 * Double(rate)
            #expect(abs(harness.backend.currentTime - expectedSourceTime) < 0.25)
        }
    }

    @Test("Live playback rate changes and spatial DSP isolation cooperate without artifacts")
    func liveSpeedChangeWithSpatialDSP() throws {
        let harness = try Harness(parameters: SpatialParameters(pan: -1, width: 0.3, mode: .isolate))
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 3.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 3_000)]
        )
        _ = try harness.backend.loadFile(at: url)
        try harness.backend.play()

        // Start at 1.0x (timePitch bypassed), switch live to 0.75x, then back to 1.0x.
        _ = try harness.backend.renderOffline(frames: 8_192)
        harness.backend.setPlaybackRate(0.75)
        #expect(harness.backend.playbackRate == 0.75)
        let slowed = try harness.backend.renderOffline(frames: 36_000)

        let range = 12_000..<32_000
        let keptLeft = ToneAnalysis.power(slowed.left, sampleRate: 48_000, frequencyHz: 1_000, range: range)
        let cutRight = ToneAnalysis.power(slowed.right, sampleRate: 48_000, frequencyHz: 3_000, range: range)
        #expect(keptLeft > 0.01)
        #expect(ToneAnalysis.decibels(cutRight, reference: keptLeft) < -20)

        // Return to 1.0x live and verify continuous rendering with finite samples.
        harness.backend.setPlaybackRate(1.0)
        #expect(harness.backend.playbackRate == 1.0)
        let restored = try harness.backend.renderOffline(frames: 16_384)
        let allFinite = restored.left.allSatisfy(\.isFinite)
        #expect(allFinite)
        #expect(ToneAnalysis.peak(restored.left, range: 8_192..<16_000) > 0.05)
    }

    @Test("A-B loop repeats seamlessly across multiple iterations without finishing or leaking adjacent sections")
    func abLoopSeamlessRepetition() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.writeSegmentedTones(
            in: harness.directory,
            segments: [
                (duration: 0.5, frequencyHz: 600),
                (duration: 0.5, frequencyHz: 1_800),
                (duration: 0.5, frequencyHz: 3_200),
            ]
        )
        let metadata = try harness.backend.loadFile(at: url)
        let loopRange = try AudioFileLoopRange(start: 0.5, end: 1.0, fileDuration: metadata.duration)
        try harness.backend.setLoopRange(loopRange)
        #expect(harness.backend.loopRange == loopRange)

        try harness.backend.seek(to: 0.5)
        try harness.backend.play()

        // Render 2.0 seconds (4 full iterations of the 0.5s A-B loop).
        let result = try harness.backend.renderOffline(frames: 96_000)
        #expect(harness.backend.state.isPlaying)
        #expect(harness.recorder.finishedCount == 0)
        #expect(harness.backend.currentTime >= 0.5 - 1e-6)
        #expect(harness.backend.currentTime <= 1.0 + 1e-6)

        // Every cycle (including the 3rd and 4th wrap) must carry the 1800 Hz loop tone only.
        for cycleStart in [10_000, 34_000, 58_000, 80_000] {
            let window = cycleStart..<(cycleStart + 10_000)
            let loopTone = ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 1_800, range: window)
            let beforeTone = ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 600, range: window)
            let afterTone = ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 3_200, range: window)
            #expect(loopTone > 0.02)
            #expect(ToneAnalysis.decibels(beforeTone, reference: loopTone) < -30)
            #expect(ToneAnalysis.decibels(afterTone, reference: loopTone) < -30)
        }
    }

    @Test("A-B loop pre-rolls from before point A and wraps to A upon reaching point B")
    func abLoopPreRollFromBeforeA() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.writeSegmentedTones(
            in: harness.directory,
            segments: [
                (duration: 0.5, frequencyHz: 600),
                (duration: 0.5, frequencyHz: 1_800),
                (duration: 0.5, frequencyHz: 3_200),
            ]
        )
        let metadata = try harness.backend.loadFile(at: url)
        let loopRange = try AudioFileLoopRange(start: 0.5, end: 1.0, fileDuration: metadata.duration)
        try harness.backend.setLoopRange(loopRange)

        // Start from 0.0s (before A = 0.5s): first 0.5s plays 600 Hz, then loops 1800 Hz without entering 3200 Hz.
        try harness.backend.play()
        let result = try harness.backend.renderOffline(frames: 84_000)

        let preRollWindow = 8_000..<18_000
        let preRoll600 = ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 600, range: preRollWindow)
        #expect(preRoll600 > 0.02)

        // After 1.0s + STFT latency (around frame 50,048), playback must have wrapped back to 1800 Hz (not 3200 Hz).
        let wrappedWindow = 60_000..<78_000
        let loopTone = ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 1_800, range: wrappedWindow)
        let afterTone = ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 3_200, range: wrappedWindow)
        #expect(loopTone > 0.02)
        #expect(ToneAnalysis.decibels(afterTone, reference: loopTone) < -30)
    }

    @Test("Long A-B loop uses double-queued streaming segments without gaps")
    func abLoopStreamingPath() async throws {
        // Force the streaming loop path by setting maxBufferedLoopDuration below the 0.5s loop span.
        let harness = try Harness(maxBufferedLoopDuration: 0.1)
        defer { harness.cleanup() }
        let url = try TestAudioFile.writeSegmentedTones(
            in: harness.directory,
            segments: [
                (duration: 0.5, frequencyHz: 600),
                (duration: 0.5, frequencyHz: 1_800),
                (duration: 0.5, frequencyHz: 3_200),
            ]
        )
        let metadata = try harness.backend.loadFile(at: url)
        let loopRange = try AudioFileLoopRange(start: 0.5, end: 1.0, fileDuration: metadata.duration)
        try harness.backend.setLoopRange(loopRange)
        try harness.backend.seek(to: 0.5)
        try harness.backend.play()

        // Two pre-queued cycles (1.0s) render synchronously without waiting for async replenishment.
        let result = try harness.backend.renderOffline(frames: 48_000)
        #expect(harness.backend.state.isPlaying)
        #expect(harness.recorder.finishedCount == 0)

        let secondCycleWindow = 32_000..<44_000
        let loopTone = ToneAnalysis.power(result.left, sampleRate: 48_000, frequencyHz: 1_800, range: secondCycleWindow)
        let afterTone = ToneAnalysis.power(
            result.left, sampleRate: 48_000, frequencyHz: 3_200, range: secondCycleWindow)
        #expect(loopTone > 0.02)
        #expect(ToneAnalysis.decibels(afterTone, reference: loopTone) < -30)
    }

    @Test("Clearing A-B loop while playing resumes normal playback through file completion")
    func clearingLoopResumesToCompletion() async throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.writeSegmentedTones(
            in: harness.directory,
            segments: [
                (duration: 0.4, frequencyHz: 1_000),
                (duration: 0.4, frequencyHz: 2_500),
            ]
        )
        let metadata = try harness.backend.loadFile(at: url)
        let loopRange = try AudioFileLoopRange(start: 0.0, end: 0.4, fileDuration: metadata.duration)
        try harness.backend.setLoopRange(loopRange)
        try harness.backend.play()

        _ = try harness.backend.renderOffline(frames: 24_000)
        #expect(harness.recorder.finishedCount == 0)

        try harness.backend.setLoopRange(nil)
        #expect(harness.backend.loopRange == nil)
        let tail = try harness.backend.renderOffline(frames: 48_000)

        let finished = await waitUntil { harness.recorder.finishedCount >= 1 }
        #expect(finished)
        #expect(ToneAnalysis.power(tail.left, sampleRate: 48_000, frequencyHz: 2_500, range: 16_000..<28_000) > 0.01)
    }

    @Test("A-B loop combined with variable playback speed preserves pitch and loops within bounds")
    func abLoopWithVariableSpeed() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.writeSegmentedTones(
            in: harness.directory,
            segments: [
                (duration: 0.5, frequencyHz: 600),
                (duration: 0.5, frequencyHz: 1_500),
                (duration: 0.5, frequencyHz: 3_000),
            ]
        )
        let metadata = try harness.backend.loadFile(at: url)
        harness.backend.setPlaybackRate(0.75)
        let loopRange = try AudioFileLoopRange(start: 0.5, end: 1.0, fileDuration: metadata.duration)
        try harness.backend.setLoopRange(loopRange)
        try harness.backend.seek(to: 0.5)
        try harness.backend.play()

        // At 0.75x, one 0.5s loop takes ~0.667s output (~32,000 frames); render 72,000 frames (>2 cycles).
        let result = try harness.backend.renderOffline(frames: 72_000)
        #expect(harness.backend.state.isPlaying)
        #expect(harness.recorder.finishedCount == 0)

        let secondCycleWindow = 46_000..<62_000
        let loopTone = ToneAnalysis.meanFramePower(
            result.left,
            sampleRate: 48_000,
            frequencyHz: 1_500,
            range: secondCycleWindow
        )
        let beforeTone = ToneAnalysis.meanFramePower(
            result.left,
            sampleRate: 48_000,
            frequencyHz: 600,
            range: secondCycleWindow
        )
        let afterTone = ToneAnalysis.meanFramePower(
            result.left,
            sampleRate: 48_000,
            frequencyHz: 3_000,
            range: secondCycleWindow
        )
        #expect(loopTone > 0.01)
        #expect(ToneAnalysis.decibels(beforeTone, reference: loopTone) < -20)
        #expect(ToneAnalysis.decibels(afterTone, reference: loopTone) < -20)
    }

    @Test("Loop range clears on file reload or unload while playback speed is preserved")
    func loopClearedAndSpeedPreservedAcrossReloads() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let first = try TestAudioFile.write(
            in: harness.directory,
            name: "first",
            duration: 1.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let second = try TestAudioFile.write(
            in: harness.directory,
            name: "second",
            duration: 0.5,
            tones: [TestAudioFile.Tone(frequencyHz: 2_000), TestAudioFile.Tone(frequencyHz: 2_000)]
        )

        // Setting a non-nil loop range without a loaded file fails; clearing is a safe no-op.
        let orphanRange = try AudioFileLoopRange(start: 0.1, end: 0.4, fileDuration: 1.0)
        #expect(throws: AudioFilePlaybackError.noFileLoaded) {
            try harness.backend.setLoopRange(orphanRange)
        }
        try harness.backend.setLoopRange(nil)

        let firstMeta = try harness.backend.loadFile(at: first)
        harness.backend.setPlaybackRate(1.25)
        harness.backend.setPitchTranspose(PitchTranspose(semitones: -2))
        harness.backend.setPitchTransposeEnabled(true)
        let loopRange = try AudioFileLoopRange(start: 0.2, end: 0.8, fileDuration: firstMeta.duration)
        try harness.backend.setLoopRange(loopRange)
        #expect(harness.backend.loopRange == loopRange)

        // Reloading clears loopRange while keeping playbackRate, isPitchTransposeEnabled, and pitchTranspose.
        _ = try harness.backend.loadFile(at: second)
        #expect(harness.backend.loopRange == nil)
        #expect(harness.backend.playbackRate == 1.25)
        #expect(harness.backend.isPitchTransposeEnabled == true)
        #expect(harness.backend.pitchTranspose == PitchTranspose(semitones: -2))

        // Out-of-bounds loop range for the shorter second file is rejected.
        #expect(throws: AudioFilePlaybackError.self) {
            try harness.backend.setLoopRange(loopRange)
        }
        #expect(harness.backend.loopRange == nil)

        harness.backend.unloadFile()
        #expect(harness.backend.loopRange == nil)
        #expect(harness.backend.playbackRate == 1.25)
        #expect(harness.backend.isPitchTransposeEnabled == true)
        #expect(harness.backend.pitchTranspose == PitchTranspose(semitones: -2))
    }

    @Test("File playback latency tracks FFT size switch and TimePitch bypass state during active rendering")
    func latencyMetricsAndDynamicFFTSwitchDuringPlayback() throws {
        let harness = try Harness(parameters: SpatialParameters(bypass: true))
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            name: "fft-switch",
            duration: 2.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 2_500)]
        )
        let metadata = try harness.backend.loadFile(at: url)
        #expect(harness.backend.latencyMetrics == nil)
        #expect(harness.backend.dspConfiguration == .standard)

        // Start playback at 1.0x with standard FFT (2048).
        try harness.backend.play()
        let stdMetrics = try #require(harness.backend.latencyMetrics)
        #expect(stdMetrics.fftSize == 2048)
        #expect(!stdMetrics.isTimePitchActive)
        #expect(stdMetrics.timePitchLatencySeconds == 0.0)
        #expect(abs(stdMetrics.dspLatencySeconds - (2048.0 / 48_000.0)) < 1e-6)

        // Render part of the audio before switching.
        let beforeSwitch = try harness.backend.renderOffline(frames: 16_384)
        #expect(beforeSwitch.left.count == 16_384)

        // Enabling variable speed (0.75x) activates TimePitch tracking immediately.
        // Note: In `.offline` manual rendering mode AVAudioUnitTimePitch reports 0 lookahead latency,
        // whereas real-time playback reports ~99.6 ms; we verify active state and non-negative reporting here.
        harness.backend.setPlaybackRate(0.75)
        let slowedMetrics = try #require(harness.backend.latencyMetrics)
        #expect(slowedMetrics.isTimePitchActive)
        #expect(slowedMetrics.timePitchLatencySeconds >= 0.0)
        #expect(slowedMetrics.totalOutputLatencySeconds >= stdMetrics.dspLatencySeconds)

        // Returning to 1.0x zeroes TimePitch latency again.
        harness.backend.setPlaybackRate(1.0)
        let restoredMetrics = try #require(harness.backend.latencyMetrics)
        #expect(!restoredMetrics.isTimePitchActive)
        #expect(restoredMetrics.timePitchLatencySeconds == 0.0)

        // Setting semitones while disabled keeps TimePitch bypassed.
        harness.backend.setPitchTranspose(PitchTranspose(semitones: -2))
        let disabledTransposeMetrics = try #require(harness.backend.latencyMetrics)
        #expect(!disabledTransposeMetrics.isTimePitchActive)
        #expect(disabledTransposeMetrics.timePitchLatencySeconds == 0.0)

        // Enabling pitch transposition at 1.0x activates TimePitch, and keeps it active at 0 semitones.
        harness.backend.setPitchTransposeEnabled(true)
        let transposedMetrics = try #require(harness.backend.latencyMetrics)
        #expect(transposedMetrics.isTimePitchActive)
        #expect(transposedMetrics.timePitchLatencySeconds >= 0.0)

        harness.backend.setPitchTranspose(.zero)
        let zeroEnabledMetrics = try #require(harness.backend.latencyMetrics)
        #expect(zeroEnabledMetrics.isTimePitchActive)

        // Disabling bypasses TimePitch again at 1.0x.
        harness.backend.setPitchTransposeEnabled(false)
        let disabledAgainMetrics = try #require(harness.backend.latencyMetrics)
        #expect(!disabledAgainMetrics.isTimePitchActive)
        #expect(disabledAgainMetrics.timePitchLatencySeconds == 0.0)

        // Switch FFT 2048 -> 1024 while playing with enabled 0-semitone transpose and active A-B loop;
        // graph rebuilds seamlessly and preserves enabled state and non-bypassed TimePitch.
        harness.backend.setPitchTranspose(.zero)
        harness.backend.setPitchTransposeEnabled(true)
        let loop = try AudioFileLoopRange(start: 0.2, end: 1.2, fileDuration: metadata.duration)
        try harness.backend.setLoopRange(loop)
        try harness.backend.updateDSPConfiguration(.lowLatency)

        #expect(harness.backend.state.isPlaying)
        #expect(harness.backend.dspConfiguration == .lowLatency)
        #expect(harness.backend.loopRange == loop)
        #expect(harness.backend.isPitchTransposeEnabled == true)
        #expect(harness.backend.pitchTranspose == .zero)
        #expect(harness.backend.graph?.timePitch.bypass == false)
        #expect(harness.backend.graph?.timePitch.pitch == 0)

        let lowMetrics = try #require(harness.backend.latencyMetrics)
        #expect(lowMetrics.fftSize == 1024)
        #expect(lowMetrics.isTimePitchActive)
        #expect(abs(lowMetrics.dspLatencySeconds - (1024.0 / 48_000.0)) < 1e-6)
        let deltaMs = (stdMetrics.dspLatencySeconds - lowMetrics.dspLatencySeconds) * 1_000.0
        #expect(abs(deltaMs - 21.333_333) < 1e-3)

        // Graph rebuild with disabled non-zero transpose at 1.0x preserves disabled state and bypass.
        harness.backend.setPitchTranspose(PitchTranspose(semitones: 3))
        harness.backend.setPitchTransposeEnabled(false)
        try harness.backend.updateDSPConfiguration(.standard)
        #expect(harness.backend.isPitchTransposeEnabled == false)
        #expect(harness.backend.pitchTranspose == PitchTranspose(semitones: 3))
        #expect(harness.backend.graph?.timePitch.bypass == true)
        #expect(harness.backend.graph?.timePitch.pitch == 0)
        try harness.backend.updateDSPConfiguration(.lowLatency)

        // Verify audio continues rendering cleanly after live FFT switch.
        let afterSwitch = try harness.backend.renderOffline(frames: 24_000)
        let tonePower = ToneAnalysis.power(
            afterSwitch.left,
            sampleRate: afterSwitch.sampleRate,
            frequencyHz: 1_000,
            range: 4_096..<20_000
        )
        #expect(tonePower > 0.01)

        // Invalid DSP configuration is rejected without stopping playback.
        #expect(throws: AudioFilePlaybackError.self) {
            try harness.backend.updateDSPConfiguration(DSPConfiguration(fftSize: 1500, hopSize: 256))
        }
        #expect(harness.backend.dspConfiguration == .lowLatency)

        harness.backend.stop()
        #expect(harness.backend.latencyMetrics == nil)
    }

    // MARK: - Pitch Transposition Offline Rendering

    @Test("Pitch transposition shifts sine frequency accurately across ±12 semitones without altering speed")
    func pitchTranspositionFrequencyAccuracy() throws {
        for semitones in [-12, -5, -2, 2, 5, 12] {
            let transpose = PitchTranspose(semitones: semitones)
            let harness = try Harness()
            defer { harness.cleanup() }
            let baseFrequency = 1_000.0
            let expectedFrequency = baseFrequency * transpose.frequencyRatio
            let url = try TestAudioFile.write(
                in: harness.directory,
                name: "pitch-\(semitones)",
                duration: 2.0,
                tones: [
                    TestAudioFile.Tone(frequencyHz: baseFrequency),
                    TestAudioFile.Tone(frequencyHz: baseFrequency),
                ]
            )
            _ = try harness.backend.loadFile(at: url)
            harness.backend.setPitchTranspose(transpose)
            harness.backend.setPitchTransposeEnabled(true)
            #expect(harness.backend.pitchTranspose == transpose)
            #expect(harness.backend.isPitchTransposeEnabled == true)

            try harness.backend.play()
            let result = try harness.backend.renderOffline(frames: 48_000)
            let range = 14_000..<42_000

            let shiftedPower = ToneAnalysis.meanFramePower(
                result.left,
                sampleRate: 48_000,
                frequencyHz: expectedFrequency,
                range: range
            )
            let originalPower = ToneAnalysis.meanFramePower(
                result.left,
                sampleRate: 48_000,
                frequencyHz: baseFrequency,
                range: range
            )
            #expect(shiftedPower > 0.01)
            #expect(ToneAnalysis.decibels(originalPower, reference: shiftedPower) < -20)
            // Playback speed remains 1.0x even when pitch is transposed.
            #expect(abs(harness.backend.currentTime - 1.0) < 0.25)
        }
    }

    @Test("Pitch transposition operates independently of variable playback speed")
    func pitchTransposeIndependentOfPlaybackSpeed() throws {
        let cases: [(rate: Float, semitones: Int)] = [
            (0.75, -2),
            (1.25, 3),
        ]
        for testCase in cases {
            let transpose = PitchTranspose(semitones: testCase.semitones)
            let harness = try Harness()
            defer { harness.cleanup() }
            let baseFrequency = 1_000.0
            let expectedFrequency = baseFrequency * transpose.frequencyRatio
            let rateOnlyFrequency = baseFrequency * Double(testCase.rate)
            let url = try TestAudioFile.write(
                in: harness.directory,
                name: "combo-\(testCase.rate)-\(testCase.semitones)",
                duration: 3.0,
                tones: [
                    TestAudioFile.Tone(frequencyHz: baseFrequency),
                    TestAudioFile.Tone(frequencyHz: baseFrequency),
                ]
            )
            _ = try harness.backend.loadFile(at: url)
            harness.backend.setPlaybackRate(testCase.rate)
            harness.backend.setPitchTranspose(transpose)
            harness.backend.setPitchTransposeEnabled(true)
            try harness.backend.play()

            let result = try harness.backend.renderOffline(frames: 48_000)
            let range = 14_000..<42_000

            let targetPower = ToneAnalysis.meanFramePower(
                result.left,
                sampleRate: 48_000,
                frequencyHz: expectedFrequency,
                range: range
            )
            let originalPower = ToneAnalysis.meanFramePower(
                result.left,
                sampleRate: 48_000,
                frequencyHz: baseFrequency,
                range: range
            )
            let rateShiftedPower = ToneAnalysis.meanFramePower(
                result.left,
                sampleRate: 48_000,
                frequencyHz: rateOnlyFrequency,
                range: range
            )
            #expect(targetPower > 0.01)
            #expect(ToneAnalysis.decibels(originalPower, reference: targetPower) < -20)
            #expect(ToneAnalysis.decibels(rateShiftedPower, reference: targetPower) < -20)
            #expect(abs(harness.backend.currentTime - Double(testCase.rate)) < 0.25)
        }
    }

    @Test("TimePitch bypass tracks enabled flag, keeps 0st active when on, and zeroes pitch off at non-1.0x")
    func liveTransposeBypassToggleAndDeclick() throws {
        let harness = try Harness(parameters: SpatialParameters(bypass: true))
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            name: "live-transpose",
            duration: 5.0,
            tones: [
                TestAudioFile.Tone(frequencyHz: 1_000),
                TestAudioFile.Tone(frequencyHz: 1_000),
            ]
        )
        _ = try harness.backend.loadFile(at: url)
        try harness.backend.play()

        // Direct matrix verification of AVAudioFilePlaybackGraph.shouldBypassTimePitch.
        #expect(AVAudioFilePlaybackGraph.shouldBypassTimePitch(rate: 1.0, isTransposeEnabled: false))
        #expect(!AVAudioFilePlaybackGraph.shouldBypassTimePitch(rate: 1.0, isTransposeEnabled: true))
        #expect(!AVAudioFilePlaybackGraph.shouldBypassTimePitch(rate: 0.75, isTransposeEnabled: false))
        #expect(!AVAudioFilePlaybackGraph.shouldBypassTimePitch(rate: 0.75, isTransposeEnabled: true))

        // Default 1.0x and disabled -> bypassed.
        #expect(harness.backend.latencyMetrics?.isTimePitchActive == false)
        #expect(harness.backend.graph?.timePitch.bypass == true)
        let declickBefore = harness.backend.graph?.resetHandle.requestedDeclickGeneration ?? 0
        _ = try harness.backend.renderOffline(frames: 8_192)

        // Changing semitones while disabled keeps TimePitch bypassed without de-click.
        harness.backend.setPitchTranspose(PitchTranspose(semitones: 2))
        #expect(harness.backend.latencyMetrics?.isTimePitchActive == false)
        #expect(harness.backend.graph?.timePitch.bypass == true)
        #expect(harness.backend.graph?.timePitch.pitch == 0)
        #expect(harness.backend.graph?.resetHandle.requestedDeclickGeneration == declickBefore)

        // Enabling transpose toggles bypass OFF and requests de-click.
        harness.backend.setPitchTransposeEnabled(true)
        #expect(harness.backend.latencyMetrics?.isTimePitchActive == true)
        #expect(harness.backend.graph?.timePitch.bypass == false)
        #expect(harness.backend.graph?.timePitch.pitch == 200)
        let declickAfterEnable = harness.backend.graph?.resetHandle.requestedDeclickGeneration ?? 0
        #expect(declickAfterEnable == declickBefore + 1)

        // Stepping across 0 semitones (+2 -> 0 -> -1 -> +5) while enabled keeps bypass OFF with zero extra de-clicks.
        harness.backend.setPitchTranspose(.zero)
        #expect(harness.backend.latencyMetrics?.isTimePitchActive == true)
        #expect(harness.backend.graph?.timePitch.bypass == false)
        #expect(harness.backend.graph?.timePitch.pitch == 0)
        harness.backend.setPitchTranspose(PitchTranspose(semitones: -1))
        harness.backend.setPitchTranspose(PitchTranspose(semitones: 5))
        let declickAfterChange = harness.backend.graph?.resetHandle.requestedDeclickGeneration ?? 0
        #expect(declickAfterChange == declickAfterEnable)

        let shifted = try harness.backend.renderOffline(frames: 32_000)
        let shiftedFreq = 1_000.0 * PitchTranspose(semitones: 5).frequencyRatio
        let shiftedPower = ToneAnalysis.power(
            shifted.left,
            sampleRate: 48_000,
            frequencyHz: shiftedFreq,
            range: 12_000..<28_000
        )
        #expect(shiftedPower > 0.01)

        // At non-1.0x speed, disabling transpose keeps TimePitch active for speed, but forces pitch = 0 cents
        // so preserved +5 semitones are NOT applied.
        harness.backend.setPlaybackRate(0.75)
        harness.backend.setPitchTransposeEnabled(false)
        #expect(harness.backend.pitchTranspose == PitchTranspose(semitones: 5))
        #expect(harness.backend.latencyMetrics?.isTimePitchActive == true)
        #expect(harness.backend.graph?.timePitch.bypass == false)
        #expect(harness.backend.graph?.timePitch.pitch == 0)
        #expect(harness.backend.graph?.resetHandle.requestedDeclickGeneration == declickAfterChange)

        let slowedDisabled = try harness.backend.renderOffline(frames: 32_000)
        let unshiftedPower = ToneAnalysis.meanFramePower(
            slowedDisabled.left,
            sampleRate: 48_000,
            frequencyHz: 1_000,
            range: 12_000..<28_000
        )
        let mistakenlyShiftedPower = ToneAnalysis.meanFramePower(
            slowedDisabled.left,
            sampleRate: 48_000,
            frequencyHz: shiftedFreq,
            range: 12_000..<28_000
        )
        #expect(unshiftedPower > 0.01)
        #expect(ToneAnalysis.decibels(mistakenlyShiftedPower, reference: unshiftedPower) < -20)

        // Returning rate to 1.0x while transpose is disabled re-enables bypass and requests de-click.
        harness.backend.setPlaybackRate(1.0)
        #expect(harness.backend.latencyMetrics?.isTimePitchActive == false)
        #expect(harness.backend.graph?.resetHandle.requestedDeclickGeneration == declickAfterChange + 1)

        let restored = try harness.backend.renderOffline(frames: 24_000)
        let leftAllFinite = restored.left.allSatisfy(\.isFinite)
        let rightAllFinite = restored.right.allSatisfy(\.isFinite)
        #expect(leftAllFinite)
        #expect(rightAllFinite)
        let restoredPower = ToneAnalysis.power(
            restored.left,
            sampleRate: 48_000,
            frequencyHz: 1_000,
            range: 10_000..<22_000
        )
        #expect(restoredPower > 0.02)
    }

    @Test("Downstream TimePitch preserves spatial isolation and center cut accuracy under pitch transposition")
    func spatialIsolationCooperatesWithPitchTransposition() throws {
        // 1. Center Cut (pan = 0, cut) with -5 semitones: center tone (2 kHz) is removed while left (500 Hz) stays.
        do {
            let transpose = PitchTranspose(semitones: -5)
            let ratio = transpose.frequencyRatio
            let harness = try Harness(parameters: SpatialParameters(pan: 0.0, width: 0.3, mode: .cut))
            defer { harness.cleanup() }
            let url = try TestAudioFile.writeMixed(in: harness.directory, duration: 2.0)
            _ = try harness.backend.loadFile(at: url)
            harness.backend.setPitchTranspose(transpose)
            harness.backend.setPitchTransposeEnabled(true)
            try harness.backend.play()

            let result = try harness.backend.renderOffline(frames: 48_000)
            let range = 14_000..<42_000
            let centerPower = ToneAnalysis.power(
                result.left,
                sampleRate: 48_000,
                frequencyHz: 2_000 * ratio,
                range: range
            )
            let leftPower = ToneAnalysis.power(
                result.left,
                sampleRate: 48_000,
                frequencyHz: 500 * ratio,
                range: range
            )
            #expect(leftPower > 0.005)
            #expect(ToneAnalysis.decibels(centerPower, reference: leftPower) < -25)
        }

        // 2. Center Isolate (pan = 0, isolate) with -12 semitones: centered 1 kHz survives while hard-panned tones drop.
        do {
            let transpose = PitchTranspose(semitones: -12)
            let ratio = transpose.frequencyRatio
            let harness = try Harness(parameters: SpatialParameters(pan: 0.0, width: 0.3, mode: .isolate))
            defer { harness.cleanup() }
            let url = try TestAudioFile.writeMixed(in: harness.directory, duration: 2.0)
            _ = try harness.backend.loadFile(at: url)
            harness.backend.setPitchTranspose(transpose)
            harness.backend.setPitchTransposeEnabled(true)
            try harness.backend.play()

            let result = try harness.backend.renderOffline(frames: 48_000)
            let range = 14_000..<42_000
            let centerPower = ToneAnalysis.power(
                result.left,
                sampleRate: 48_000,
                frequencyHz: 2_000 * ratio,
                range: range
            )
            let leftPower = ToneAnalysis.power(
                result.left,
                sampleRate: 48_000,
                frequencyHz: 500 * ratio,
                range: range
            )
            #expect(centerPower > 0.005)
            #expect(ToneAnalysis.decibels(leftPower, reference: centerPower) < -25)
        }
    }

    // MARK: - Makeup Gain & Clip Protection

    @Test("Makeup gain compensates isolated level, restores 0 dB on bypass, limits overs, and keeps spectrum pre-gain")
    func makeupGainAndClipProtection() throws {
        func render(parameters: SpatialParameters, amplitude: Float) throws -> (
            result: AudioFileOfflineRenderResult, snapshot: SpatialSpectrumSnapshot
        ) {
            let harness = try Harness(parameters: parameters)
            defer { harness.cleanup() }
            harness.spectrum.setConsumerActive(true)
            let tone = TestAudioFile.Tone(frequencyHz: 1_000, amplitude: amplitude)
            let url = try TestAudioFile.write(
                in: harness.directory,
                name: "makeup-\(Int(parameters.makeupGainDb))-\(parameters.bypass)",
                duration: 0.75,
                tones: [tone, tone]
            )
            _ = try harness.backend.loadFile(at: url)
            try harness.backend.play()
            let result = try harness.backend.renderOffline(frames: 32_768)
            let snapshot = harness.spectrum.latestSnapshot()
            #expect(!snapshot.isSilent)
            return (result, snapshot)
        }

        let range = 8_192..<28_672
        let run0 = try render(
            parameters: SpatialParameters(pan: 0.0, width: 0.4, mode: .isolate, depth: 1.0, makeupGainDb: 0.0),
            amplitude: 0.1
        )
        let run6 = try render(
            parameters: SpatialParameters(pan: 0.0, width: 0.4, mode: .isolate, depth: 1.0, makeupGainDb: 6.0),
            amplitude: 0.1
        )
        let runBypass = try render(
            parameters: SpatialParameters(
                pan: 0.0,
                width: 0.4,
                mode: .isolate,
                depth: 1.0,
                bypass: true,
                makeupGainDb: 12.0
            ),
            amplitude: 0.1
        )

        let power0 = ToneAnalysis.power(run0.result.left, sampleRate: 48_000, frequencyHz: 1_000, range: range)
        let power6 = ToneAnalysis.power(run6.result.left, sampleRate: 48_000, frequencyHz: 1_000, range: range)
        let powerBypass = ToneAnalysis.power(
            runBypass.result.left,
            sampleRate: 48_000,
            frequencyHz: 1_000,
            range: range
        )
        #expect(power0 > 0.005)
        #expect(abs(ToneAnalysis.decibels(power6, reference: power0) - 6.0) < 0.3)
        #expect(abs(ToneAnalysis.decibels(powerBypass, reference: power0)) < 0.2)

        let run12 = try render(
            parameters: SpatialParameters(pan: 0.0, width: 0.4, mode: .isolate, depth: 1.0, makeupGainDb: 12.0),
            amplitude: 0.1
        )
        #expect(run0.snapshot.cells == run12.snapshot.cells)

        let runHot = try render(
            parameters: SpatialParameters(pan: 0.0, width: 1.0, mode: .isolate, depth: 1.0, makeupGainDb: 12.0),
            amplitude: 0.85
        )
        #expect(runHot.result.left.allSatisfy { $0.isFinite && abs($0) <= 1.0 })
        #expect(runHot.result.right.allSatisfy { $0.isFinite && abs($0) <= 1.0 })
    }
}

extension TestAudioFile {
    /// Stereo WAV built from consecutive sine-tone segments for A-B loop verification.
    static func writeSegmentedTones(
        in directory: URL,
        name: String = "segmented",
        sampleRate: Double = 48_000,
        segments: [(duration: Double, frequencyHz: Double)]
    ) throws -> URL {
        let totalFrames = segments.reduce(0) { $0 + Int(($1.duration * sampleRate).rounded()) }
        let url = directory.appendingPathComponent("\(name).wav")
        guard
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 2,
                interleaved: false
            ),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalFrames)),
            let channels = buffer.floatChannelData
        else {
            throw AudioFilePlaybackError.invalidAudioFormat(description: "test buffer")
        }
        buffer.frameLength = AVAudioFrameCount(totalFrames)
        var cursor = 0
        for segment in segments {
            let segmentFrames = Int((segment.duration * sampleRate).rounded())
            for localFrame in 0..<segmentFrames {
                let time = Double(localFrame) / sampleRate
                let sample = 0.3 * Float(sin(2 * Double.pi * segment.frequencyHz * time))
                channels[0][cursor] = sample
                channels[1][cursor] = sample
                cursor += 1
            }
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        return url
    }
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
