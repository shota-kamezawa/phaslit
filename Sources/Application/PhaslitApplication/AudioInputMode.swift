import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitFilePlayback
import PhaslitLiveCapture

/// Audio input source selected by the user.
package enum AudioInputMode: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    /// Captures audio from other apps via Core Audio Process Tap.
    case liveCapture
    /// Plays a local audio file.
    case filePlayback
}

/// Coordinates `ProcessTapAudioEngine` and `AudioFilePlaybackEngine` so that at most one of them owns audio I/O.
///
/// Leaving a mode always tears down its I/O resources (Process Tap / Aggregate Device and target app unmute for
/// live capture; `AVAudioEngine` for file playback) before the other mode starts.
package final class AudioInputCoordinator: @unchecked Sendable {
    package let liveEngine: ProcessTapAudioEngine
    package let fileEngine: AudioFilePlaybackEngine

    private let lock = NSLock()
    private var currentMode: AudioInputMode = .liveCapture
    private var currentOutputDeviceSelection: AudioOutputDeviceSelection

    package init(
        liveEngine: ProcessTapAudioEngine,
        fileEngine: AudioFilePlaybackEngine,
        outputDeviceSelection: AudioOutputDeviceSelection = .systemDefault
    ) {
        self.liveEngine = liveEngine
        self.fileEngine = fileEngine
        self.currentOutputDeviceSelection = outputDeviceSelection
        liveEngine.setOutputDeviceSelection(outputDeviceSelection)
        fileEngine.setOutputDeviceSelection(outputDeviceSelection)
    }

    deinit {
        shutdown()
    }

    /// Shared output device selection synchronized across live capture and file playback engines.
    package var outputDeviceSelection: AudioOutputDeviceSelection {
        lock.lock()
        defer { lock.unlock() }
        return currentOutputDeviceSelection
    }

    /// Synchronizes the target output device selection to both live capture and file playback engines.
    package func setOutputDeviceSelection(_ selection: AudioOutputDeviceSelection) {
        lock.lock()
        currentOutputDeviceSelection = selection
        lock.unlock()
        liveEngine.setOutputDeviceSelection(selection)
        fileEngine.setOutputDeviceSelection(selection)
    }

    /// Currently selected input mode.
    package var mode: AudioInputMode {
        get {
            lock.lock()
            defer { lock.unlock() }
            return currentMode
        }
        set {
            switchMode(to: newValue)
        }
    }

    /// Switches the input mode, tearing down the previously active mode first. No-op when the mode is unchanged.
    package func switchMode(to newMode: AudioInputMode) {
        let previousMode = exchangeMode(newMode)
        guard previousMode != newMode else {
            return
        }
        tearDown(previousMode)
    }

    /// Active STFT / DSP configuration applied across both engines.
    package var dspConfiguration: DSPConfiguration {
        switch mode {
        case .liveCapture:
            return liveEngine.dspConfiguration
        case .filePlayback:
            return fileEngine.dspConfiguration
        }
    }

    /// Latest latency metrics for the active input mode, or `nil` when inactive.
    package var currentLatencyMetrics: AudioLatencyMetrics? {
        switch mode {
        case .liveCapture:
            return liveEngine.latencyMetrics.map { .liveCapture($0) }
        case .filePlayback:
            return fileEngine.latencyMetrics.map { .filePlayback($0) }
        }
    }

    /// Updates the STFT / DSP configuration on both engines, reinitializing whichever engine is active.
    package func updateDSPConfiguration(_ configuration: DSPConfiguration) throws {
        let previousLive = liveEngine.dspConfiguration
        let previousFile = fileEngine.dspConfiguration
        switch mode {
        case .liveCapture:
            try fileEngine.updateDSPConfiguration(configuration)
            do {
                try liveEngine.updateDSPConfiguration(configuration)
            } catch {
                try? fileEngine.updateDSPConfiguration(previousFile)
                throw error
            }
        case .filePlayback:
            try liveEngine.updateDSPConfiguration(configuration)
            do {
                try fileEngine.updateDSPConfiguration(configuration)
            } catch {
                try? liveEngine.updateDSPConfiguration(previousLive)
                throw error
            }
        }
    }

    // MARK: - Live Capture

    /// Releases file playback resources, then starts live capture for `source`.
    @discardableResult
    package func startLiveCapture(source: AudioCaptureSource) throws -> AudioOutputDevice {
        fileEngine.releasePlaybackResources()
        _ = exchangeMode(.liveCapture)
        return try liveEngine.start(source: source)
    }

    package func stopLiveCapture() {
        liveEngine.stop()
    }

    package func setLivePitchTranspose(_ transpose: PitchTranspose) {
        liveEngine.setPitchTranspose(transpose)
    }

    package func setLivePitchTransposeEnabled(_ enabled: Bool) {
        liveEngine.setPitchTransposeEnabled(enabled)
    }

    // MARK: - File Playback

    /// Loads `url`, stopping live capture and switching to file playback on success.
    @discardableResult
    package func loadAudioFile(at url: URL) throws -> AudioFileMetadata {
        let metadata = try fileEngine.loadFile(at: url)
        switchMode(to: .filePlayback)
        return metadata
    }

    /// Stops live capture if needed, then starts or resumes file playback.
    package func playFile() throws {
        liveEngine.stop()
        _ = exchangeMode(.filePlayback)
        try fileEngine.play()
    }

    package func pauseFile() {
        fileEngine.pause()
    }

    package func stopFile() {
        fileEngine.stop()
    }

    package func seekFile(to time: TimeInterval) throws {
        try fileEngine.seek(to: time)
    }

    package func setFilePlaybackRate(_ rate: Float) {
        fileEngine.setPlaybackRate(rate)
    }

    package func setFilePitchTranspose(_ transpose: PitchTranspose) {
        fileEngine.setPitchTranspose(transpose)
    }

    package func setFilePitchTransposeEnabled(_ enabled: Bool) {
        fileEngine.setPitchTransposeEnabled(enabled)
    }

    package func setFileLoopRange(_ range: AudioFileLoopRange?) throws {
        try fileEngine.setLoopRange(range)
    }

    package func unloadFile() {
        fileEngine.unloadFile()
    }

    // MARK: - Teardown

    /// Stops live capture and releases file playback I/O (loaded file metadata is preserved).
    package func stopAll() {
        liveEngine.stop()
        fileEngine.releasePlaybackResources()
    }

    /// Clears event handlers and releases every audio resource, including the loaded file.
    package func shutdown() {
        liveEngine.setEventHandler(nil)
        fileEngine.setEventHandler(nil)
        liveEngine.stop()
        fileEngine.unloadFile()
    }

    private func exchangeMode(_ newMode: AudioInputMode) -> AudioInputMode {
        lock.lock()
        defer { lock.unlock() }
        let previous = currentMode
        currentMode = newMode
        return previous
    }

    private func tearDown(_ mode: AudioInputMode) {
        switch mode {
        case .liveCapture:
            liveEngine.stop()
        case .filePlayback:
            fileEngine.releasePlaybackResources()
        }
    }
}
