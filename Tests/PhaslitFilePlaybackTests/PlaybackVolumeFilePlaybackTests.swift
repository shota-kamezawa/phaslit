import AVFAudio
import Foundation
import PhaslitDSP
import Testing

@testable import PhaslitFilePlayback

@Suite("PlaybackVolume File Playback Tests")
struct PlaybackVolumeFilePlaybackTests {
    @Test("Gain accuracy (1.0 / 0.5 / 0.0) and mute silence in offline file playback (TimePitch bypassed)")
    func gainAccuracyAndMuteWithTimePitchBypassed() throws {
        let dir = try TestAudioFile.makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sampleRate = 48_000.0
        let url = try TestAudioFile.write(
            in: dir,
            name: "playback-volume-bypass-tp",
            sampleRate: sampleRate,
            duration: 1.0,
            tones: [
                .init(frequencyHz: 440, amplitude: 0.4),
                .init(frequencyHz: 440, amplitude: 0.4),
            ]
        )

        func renderWithVolume(_ volume: PlaybackVolumeParameters) throws -> AudioFileOfflineRenderResult {
            let parameterStore = SpatialParameterStore(initial: SpatialParameters(bypass: false))
            let volumeStore = PlaybackVolumeStore(initial: volume)
            let backend = AVAudioFilePlaybackBackend(
                dspConfiguration: .standard,
                configuredSpectralProcessorFactory: { configuration, rate in
                    SpatialIsolationProcessor(
                        parameterStore: parameterStore,
                        smoothingFactor: 1.0,
                        fftSize: configuration.fftSize
                    )
                },
                playbackVolumeStore: volumeStore,
                manualRendering: ManualRenderingConfiguration(sampleRate: sampleRate, maximumFrameCount: 1_024)
            )
            _ = try backend.loadFile(at: url)
            try backend.play()
            let rendered = try backend.renderOffline(frames: 16_384)
            backend.unloadFile()
            return rendered
        }

        let steadyRange = 8_192..<14_336
        let unity = try renderWithVolume(PlaybackVolumeParameters(gain: 1.0, isMuted: false))
        let half = try renderWithVolume(PlaybackVolumeParameters(gain: 0.5, isMuted: false))
        let zero = try renderWithVolume(PlaybackVolumeParameters(gain: 0.0, isMuted: false))
        let muted = try renderWithVolume(PlaybackVolumeParameters(gain: 0.8, isMuted: true))

        let unityPeak = ToneAnalysis.peak(unity.left, range: steadyRange)
        let halfPeak = ToneAnalysis.peak(half.left, range: steadyRange)
        let zeroPeak = ToneAnalysis.peak(zero.left, range: steadyRange)
        let mutedPeak = ToneAnalysis.peak(muted.left, range: steadyRange)

        #expect(abs(unityPeak - 0.4) < 0.02)
        #expect(abs(halfPeak / unityPeak - 0.5) < 0.02)
        #expect(zeroPeak < 1e-6)
        #expect(mutedPeak < 1e-6)
        #expect(ToneAnalysis.peak(muted.right, range: steadyRange) < 1e-6)
    }

    @Test("Playback volume and mute remain effective when SpatialParameters.bypass is true")
    func effectiveDuringSpatialBypass() throws {
        let dir = try TestAudioFile.makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sampleRate = 48_000.0
        let url = try TestAudioFile.write(
            in: dir,
            name: "playback-volume-spatial-bypass",
            sampleRate: sampleRate,
            duration: 1.5,
            tones: [
                .init(frequencyHz: 440, amplitude: 0.4),
                .init(frequencyHz: 880, amplitude: 0.3),
            ]
        )

        let parameterStore = SpatialParameterStore(
            initial: SpatialParameters(pan: -1.0, width: 0.1, mode: .isolate, depth: 1.0, bypass: true)
        )
        let volumeStore = PlaybackVolumeStore(initial: PlaybackVolumeParameters(gain: 1.0, isMuted: false))
        let backend = AVAudioFilePlaybackBackend(
            dspConfiguration: .standard,
            configuredSpectralProcessorFactory: { configuration, _ in
                SpatialIsolationProcessor(
                    parameterStore: parameterStore,
                    smoothingFactor: 1.0,
                    fftSize: configuration.fftSize
                )
            },
            playbackVolumeStore: volumeStore,
            manualRendering: ManualRenderingConfiguration(sampleRate: sampleRate, maximumFrameCount: 1_024)
        )
        _ = try backend.loadFile(at: url)
        try backend.play()

        let unityChunk = try backend.renderOffline(frames: 8_192)
        let unityPeakL = ToneAnalysis.peak(unityChunk.left, range: 4_096..<8_192)
        let unityPeakR = ToneAnalysis.peak(unityChunk.right, range: 4_096..<8_192)
        #expect(unityPeakL > 0.35)
        #expect(unityPeakR > 0.25)

        // Bypassed AVAudioUnitTimePitch still pre-pulls 4,096 frames on offline start
        // (3,072 frames ahead at maximumFrameCount 1,024); render past lookahead + 5 ms ramp.
        backend.setPlaybackVolume(PlaybackVolumeParameters(gain: 0.5, isMuted: false))
        let halfChunk = try backend.renderOffline(frames: 12_288)
        let halfPeakL = ToneAnalysis.peak(halfChunk.left, range: 8_192..<12_288)
        let halfPeakR = ToneAnalysis.peak(halfChunk.right, range: 8_192..<12_288)
        #expect(abs(halfPeakL / unityPeakL - 0.5) < 0.02)
        #expect(abs(halfPeakR / unityPeakR - 0.5) < 0.02)

        backend.setPlaybackVolume(PlaybackVolumeParameters(gain: 0.5, isMuted: true))
        let mutedChunk = try backend.renderOffline(frames: 12_288)
        #expect(ToneAnalysis.peak(mutedChunk.left, range: 8_192..<12_288) < 1e-5)
        #expect(ToneAnalysis.peak(mutedChunk.right, range: 8_192..<12_288) < 1e-5)
        backend.unloadFile()
    }

    @Test("Playback volume and mute remain effective when AVAudioUnitTimePitch is active")
    func effectiveWhenTimePitchIsActive() throws {
        let dir = try TestAudioFile.makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sampleRate = 48_000.0
        let url = try TestAudioFile.write(
            in: dir,
            name: "playback-volume-timepitch-active",
            sampleRate: sampleRate,
            duration: 2.0,
            tones: [
                .init(frequencyHz: 440, amplitude: 0.4),
                .init(frequencyHz: 440, amplitude: 0.4),
            ]
        )

        let volumeStore = PlaybackVolumeStore(initial: PlaybackVolumeParameters(gain: 1.0, isMuted: false))
        let backend = AVAudioFilePlaybackBackend(
            dspConfiguration: .standard,
            playbackVolumeStore: volumeStore,
            manualRendering: ManualRenderingConfiguration(sampleRate: sampleRate, maximumFrameCount: 1_024)
        )
        backend.setPlaybackRate(0.85)
        backend.setPitchTranspose(PitchTranspose(semitones: 2))
        backend.setPitchTransposeEnabled(true)

        _ = try backend.loadFile(at: url)
        try backend.play()

        let unityChunk = try backend.renderOffline(frames: 24_576)
        let unityRMS = rms(unityChunk.left[16_384..<24_576])
        #expect(unityRMS > 0.15)

        backend.setPlaybackVolume(PlaybackVolumeParameters(gain: 0.5, isMuted: false))
        let halfChunk = try backend.renderOffline(frames: 24_576)
        let halfRMS = rms(halfChunk.left[16_384..<24_576])
        #expect(abs(halfRMS / unityRMS - 0.5) < 0.08)

        backend.setPlaybackVolume(PlaybackVolumeParameters(gain: 0.5, isMuted: true))
        let mutedChunk = try backend.renderOffline(frames: 24_576)
        #expect(ToneAnalysis.peak(mutedChunk.left, range: 16_384..<24_576) < 1e-4)
        #expect(ToneAnalysis.peak(mutedChunk.right, range: 16_384..<24_576) < 1e-4)
        backend.unloadFile()
    }

    @Test("Abrupt mute and volume step transitions are smoothed without click discontinuities")
    func abruptVolumeAndMuteChangesSuppressClicks() throws {
        let dir = try TestAudioFile.makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sampleRate = 48_000.0
        let frequencyHz = 100.0
        let amplitude: Float = 0.6
        let url = try TestAudioFile.write(
            in: dir,
            name: "playback-volume-declick",
            sampleRate: sampleRate,
            duration: 1.0,
            tones: [
                .init(frequencyHz: frequencyHz, amplitude: amplitude),
                .init(frequencyHz: frequencyHz, amplitude: amplitude),
            ]
        )

        let volumeStore = PlaybackVolumeStore(initial: PlaybackVolumeParameters(gain: 1.0, isMuted: false))
        let backend = AVAudioFilePlaybackBackend(
            dspConfiguration: .standard,
            playbackVolumeStore: volumeStore,
            manualRendering: ManualRenderingConfiguration(sampleRate: sampleRate, maximumFrameCount: 512)
        )
        _ = try backend.loadFile(at: url)
        try backend.play()

        // Warm up STFT latency.
        let warmup = try backend.renderOffline(frames: 4_096)
        var lastSample = warmup.left.last ?? 0

        // Bypassed AVAudioUnitTimePitch pre-pulls 3,584 frames ahead at maximumFrameCount 512;
        // render 8,192 frames so the tail window (6,144..<8,192) is 53-96 ms past the transition.
        // Abrupt mute toggle: 1.0 -> muted (0.0).
        backend.setPlaybackVolume(PlaybackVolumeParameters(gain: 1.0, isMuted: true))
        let muteTransition = try backend.renderOffline(frames: 8_192)

        // Abrupt unmute toggle: muted -> 1.0.
        backend.setPlaybackVolume(PlaybackVolumeParameters(gain: 1.0, isMuted: false))
        let unmuteTransition = try backend.renderOffline(frames: 8_192)
        backend.unloadFile()

        // Natural max step of 100 Hz sine at 48 kHz with amp 0.6 is ~0.0079; an unsmoothed mute click would be up to 0.6.
        let maxAllowedStep: Float = 0.03
        var maxObservedStep: Float = 0
        for sample in muteTransition.left {
            maxObservedStep = max(maxObservedStep, abs(sample - lastSample))
            lastSample = sample
        }
        for sample in unmuteTransition.left {
            maxObservedStep = max(maxObservedStep, abs(sample - lastSample))
            lastSample = sample
        }

        #expect(maxObservedStep < maxAllowedStep)
        #expect(ToneAnalysis.peak(muteTransition.left, range: 6_144..<8_192) < 1e-4)
        #expect(ToneAnalysis.peak(unmuteTransition.left, range: 6_144..<8_192) > 0.5)
    }

    @Test("2D spectrum analysis stays pre-fader and invariant to playback volume and mute changes")
    func spectrumAnalysisIsPreFaderInvariant() throws {
        let dir = try TestAudioFile.makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sampleRate = 48_000.0
        let url = try TestAudioFile.write(
            in: dir,
            name: "playback-volume-prefader-spectrum",
            sampleRate: sampleRate,
            duration: 1.0,
            tones: [
                .init(frequencyHz: 1_000, amplitude: 0.4),
                .init(frequencyHz: 1_000, amplitude: 0.4),
            ]
        )

        func captureSpectrum(volume: PlaybackVolumeParameters) throws -> SpatialSpectrumSnapshot {
            let parameterStore = SpatialParameterStore(initial: SpatialParameters())
            let spectrumBuffer = SpatialSpectrumBuffer()
            let volumeStore = PlaybackVolumeStore(initial: volume)
            let backend = AVAudioFilePlaybackBackend(
                dspConfiguration: .standard,
                configuredSpectralProcessorFactory: { configuration, rate in
                    let analyzer = SpatialSpectrumAnalyzer(
                        fftSize: configuration.fftSize,
                        sampleRate: rate,
                        buffer: spectrumBuffer
                    )
                    return SpatialIsolationProcessor(
                        parameterStore: parameterStore,
                        smoothingFactor: 1.0,
                        spectrumAnalyzer: analyzer,
                        fftSize: configuration.fftSize
                    )
                },
                playbackVolumeStore: volumeStore,
                manualRendering: ManualRenderingConfiguration(sampleRate: sampleRate, maximumFrameCount: 1_024)
            )
            _ = try backend.loadFile(at: url)
            try backend.play()
            _ = try backend.renderOffline(frames: 8_192)
            backend.unloadFile()
            return spectrumBuffer.latestSnapshot()
        }

        let fullFrame = try captureSpectrum(volume: PlaybackVolumeParameters(gain: 1.0, isMuted: false))
        let halfFrame = try captureSpectrum(volume: PlaybackVolumeParameters(gain: 0.25, isMuted: false))
        let mutedFrame = try captureSpectrum(volume: PlaybackVolumeParameters(gain: 1.0, isMuted: true))

        #expect(fullFrame.peakNormalizedLevel > 0.1)
        #expect(abs(fullFrame.peakNormalizedLevel - halfFrame.peakNormalizedLevel) < 1e-5)
        #expect(abs(fullFrame.peakNormalizedLevel - mutedFrame.peakNormalizedLevel) < 1e-5)
        #expect(fullFrame.cells.count == mutedFrame.cells.count)
        for index in 0..<fullFrame.cells.count {
            #expect(abs(fullFrame.cells[index] - mutedFrame.cells[index]) < 1e-5)
        }
    }

    @Test("AudioFilePlaybackEngine shares PlaybackVolumeStore and exposes volume accessors")
    func enginePlaybackVolumeStoreSharing() {
        let sharedStore = PlaybackVolumeStore(initial: PlaybackVolumeParameters(gain: 0.7, isMuted: false))
        let parameterStore = SpatialParameterStore()
        let engine = AudioFilePlaybackEngine(
            parameterStore: parameterStore,
            playbackVolumeStore: sharedStore
        )

        #expect(engine.playbackVolume == PlaybackVolumeParameters(gain: 0.7, isMuted: false))
        engine.setPlaybackVolume(PlaybackVolumeParameters(gain: 0.35, isMuted: true))
        #expect(sharedStore.load() == PlaybackVolumeParameters(gain: 0.35, isMuted: true))
        #expect(engine.playbackVolume == PlaybackVolumeParameters(gain: 0.35, isMuted: true))
    }
}

private func rms(_ samples: ArraySlice<Float>) -> Float {
    guard !samples.isEmpty else {
        return 0
    }
    var sum: Float = 0
    for sample in samples {
        sum += sample * sample
    }
    return sqrt(sum / Float(samples.count))
}
