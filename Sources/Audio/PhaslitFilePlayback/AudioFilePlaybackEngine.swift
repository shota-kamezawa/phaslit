import AVFAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP

/// Manages loading and playback of one local audio file through the Phaslit DSP graph.
///
/// Thin, thread-safe facade over an `AudioFilePlaybackBackend` (`AVAudioFilePlaybackBackend` by default).
package final class AudioFilePlaybackEngine: @unchecked Sendable {
    private let backend: any AudioFilePlaybackBackend

    package init(backend: any AudioFilePlaybackBackend = AVAudioFilePlaybackBackend()) {
        self.backend = backend
    }

    /// Creates an engine whose playback graph runs `SpatialIsolationProcessor` connected lock-free to `parameterStore`.
    package convenience init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        parameterStore: SpatialParameterStore,
        smoothingFactor: Float = SpatialIsolationProcessor.defaultSmoothingFactor,
        spectrumBuffer: SpatialSpectrumBuffer? = nil,
        outputDeviceSelection: AudioOutputDeviceSelection = .systemDefault
    ) {
        self.init(
            backend: AVAudioFilePlaybackBackend(
                dspConfiguration: dspConfiguration,
                configuredSpectralProcessorFactory: { configuration, sampleRate in
                    let analyzer = spectrumBuffer.map {
                        SpatialSpectrumAnalyzer(
                            fftSize: configuration.fftSize,
                            sampleRate: sampleRate,
                            buffer: $0
                        )
                    }
                    return SpatialIsolationProcessor(
                        parameterStore: parameterStore,
                        smoothingFactor: smoothingFactor,
                        spectrumAnalyzer: analyzer,
                        fftSize: configuration.fftSize
                    )
                },
                outputDeviceSelection: outputDeviceSelection
            )
        )
    }

    deinit {
        backend.setEventHandler(nil)
        backend.unloadFile()
    }

    package var state: AudioFilePlaybackState {
        backend.state
    }

    package var loadedFile: AudioFileMetadata? {
        backend.state.loadedFile
    }

    /// Active output device resolved for the current playback session, or `nil` when not playing.
    package var activeOutputDevice: AudioOutputDevice? {
        backend.state.activeOutputDevice
    }

    /// Current playback position in seconds.
    package var currentTime: TimeInterval {
        backend.currentTime
    }

    /// Duration of the loaded file in seconds (`0` when no file is loaded).
    package var duration: TimeInterval {
        backend.state.loadedFile?.duration ?? 0
    }

    /// Pitch-preserving playback rate clamped to `AudioFilePlaybackSpeed.range`.
    package var playbackRate: Float {
        backend.playbackRate
    }

    /// Pitch transposition clamped to `PitchTranspose.semitoneRange` (±12 semitones).
    package var pitchTranspose: PitchTranspose {
        backend.pitchTranspose
    }

    /// Whether pitch transposition is currently enabled (`false` = bypassed at `1.0x`, `0` cents otherwise).
    package var isPitchTransposeEnabled: Bool {
        backend.isPitchTransposeEnabled
    }

    /// Active A-B loop range, or `nil` when looping is disabled.
    package var loopRange: AudioFileLoopRange? {
        backend.loopRange
    }

    /// Active STFT / DSP configuration used by the playback graph.
    package var dspConfiguration: DSPConfiguration {
        backend.dspConfiguration
    }

    /// Active output device selection (defaults to `.systemDefault`).
    package var outputDeviceSelection: AudioOutputDeviceSelection {
        backend.outputDeviceSelection
    }

    /// Current output pipeline latency metrics, or `nil` when playback is inactive.
    package var latencyMetrics: FilePlaybackLatencyMetrics? {
        backend.latencyMetrics
    }

    package func setEventHandler(_ handler: (@Sendable (AudioFilePlaybackEvent) -> Void)?) {
        backend.setEventHandler(handler)
    }

    /// Validates and loads `url`. On failure any previously loaded file keeps playing/loaded.
    @discardableResult
    package func loadFile(at url: URL) throws -> AudioFileMetadata {
        try backend.loadFile(at: url)
    }

    package func play() throws {
        try backend.play()
    }

    package func pause() {
        backend.pause()
    }

    /// Stops playback and rewinds to the start while keeping the file loaded.
    package func stop() {
        backend.stop()
    }

    package func seek(to time: TimeInterval) throws {
        try backend.seek(to: time)
    }

    /// Updates playback speed while preserving pitch. Values outside `AudioFilePlaybackSpeed.range` are clamped.
    package func setPlaybackRate(_ rate: Float) {
        backend.setPlaybackRate(rate)
    }

    /// Updates pitch transposition independently of playback speed.
    package func setPitchTranspose(_ transpose: PitchTranspose) {
        backend.setPitchTranspose(transpose)
    }

    /// Enables or disables pitch transposition while preserving the configured semitone offset.
    package func setPitchTransposeEnabled(_ enabled: Bool) {
        backend.setPitchTransposeEnabled(enabled)
    }

    /// Applies or clears (`nil`) the active A-B loop interval.
    package func setLoopRange(_ range: AudioFileLoopRange?) throws {
        try backend.setLoopRange(range)
    }

    /// Updates the STFT / DSP configuration and reinitializes the audio graph safely if active.
    package func updateDSPConfiguration(_ configuration: DSPConfiguration) throws {
        try backend.updateDSPConfiguration(configuration)
    }

    /// Updates the target output device selection.
    package func setOutputDeviceSelection(_ selection: AudioOutputDeviceSelection) {
        backend.setOutputDeviceSelection(selection)
    }

    /// Stops playback and releases audio I/O resources while preserving the loaded file.
    package func releasePlaybackResources() {
        backend.releasePlaybackResources()
    }

    package func unloadFile() {
        backend.unloadFile()
    }
}
