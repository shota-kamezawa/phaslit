import AVFAudio
import Foundation
import PhaslitDSP

/// Manages loading and playback of one local audio file through the Phaslit DSP graph.
///
/// Thin, thread-safe facade over an `AudioFilePlaybackBackend` (`AVAudioFilePlaybackBackend` by default).
public final class AudioFilePlaybackEngine: @unchecked Sendable {
    private let backend: any AudioFilePlaybackBackend

    public init(backend: any AudioFilePlaybackBackend = AVAudioFilePlaybackBackend()) {
        self.backend = backend
    }

    /// Creates an engine whose playback graph runs `SpatialIsolationProcessor` connected lock-free to `parameterStore`.
    public convenience init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        parameterStore: SpatialParameterStore,
        smoothingFactor: Float = SpatialIsolationProcessor.defaultSmoothingFactor,
        spectrumBuffer: SpatialSpectrumBuffer? = nil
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
                }
            )
        )
    }

    deinit {
        backend.setEventHandler(nil)
        backend.unloadFile()
    }

    public var state: AudioFilePlaybackState {
        backend.state
    }

    public var loadedFile: AudioFileMetadata? {
        backend.state.loadedFile
    }

    /// Current playback position in seconds.
    public var currentTime: TimeInterval {
        backend.currentTime
    }

    /// Duration of the loaded file in seconds (`0` when no file is loaded).
    public var duration: TimeInterval {
        backend.state.loadedFile?.duration ?? 0
    }

    /// Pitch-preserving playback rate clamped to `AudioFilePlaybackSpeed.range`.
    public var playbackRate: Float {
        backend.playbackRate
    }

    /// Active A-B loop range, or `nil` when looping is disabled.
    public var loopRange: AudioFileLoopRange? {
        backend.loopRange
    }

    /// Active STFT / DSP configuration used by the playback graph.
    public var dspConfiguration: DSPConfiguration {
        backend.dspConfiguration
    }

    /// Current output pipeline latency metrics, or `nil` when playback is inactive.
    public var latencyMetrics: FilePlaybackLatencyMetrics? {
        backend.latencyMetrics
    }

    public func setEventHandler(_ handler: (@Sendable (AudioFilePlaybackEvent) -> Void)?) {
        backend.setEventHandler(handler)
    }

    /// Validates and loads `url`. On failure any previously loaded file keeps playing/loaded.
    @discardableResult
    public func loadFile(at url: URL) throws -> AudioFileMetadata {
        try backend.loadFile(at: url)
    }

    public func play() throws {
        try backend.play()
    }

    public func pause() {
        backend.pause()
    }

    /// Stops playback and rewinds to the start while keeping the file loaded.
    public func stop() {
        backend.stop()
    }

    public func seek(to time: TimeInterval) throws {
        try backend.seek(to: time)
    }

    /// Updates playback speed while preserving pitch. Values outside `AudioFilePlaybackSpeed.range` are clamped.
    public func setPlaybackRate(_ rate: Float) {
        backend.setPlaybackRate(rate)
    }

    /// Applies or clears (`nil`) the active A-B loop interval.
    public func setLoopRange(_ range: AudioFileLoopRange?) throws {
        try backend.setLoopRange(range)
    }

    /// Updates the STFT / DSP configuration and reinitializes the audio graph safely if active.
    public func updateDSPConfiguration(_ configuration: DSPConfiguration) throws {
        try backend.updateDSPConfiguration(configuration)
    }

    /// Stops playback and releases audio I/O resources while preserving the loaded file.
    public func releasePlaybackResources() {
        backend.releasePlaybackResources()
    }

    public func unloadFile() {
        backend.unloadFile()
    }
}
