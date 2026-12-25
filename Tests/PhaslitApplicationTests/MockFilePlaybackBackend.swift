import AVFAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitFilePlayback

/// Scriptable in-memory file playback backend for coordinator and application integration tests.
final class MockFilePlaybackBackend: AudioFilePlaybackBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var currentState: AudioFilePlaybackState = .idle
    private var playbackGraphActive = false
    private var position: TimeInterval = 0
    private var rate: Float = AudioFilePlaybackSpeed.defaultRate
    private var transposeEnabled = false
    private var transpose: PitchTranspose = .zero
    private var activeLoopRange: AudioFileLoopRange?
    private var currentDSPConfiguration: DSPConfiguration = .standard
    private var currentOutputDeviceSelection: AudioOutputDeviceSelection = .systemDefault
    private var handler: (@Sendable (AudioFilePlaybackEvent) -> Void)?

    private(set) var loadCount = 0
    private(set) var playCount = 0
    private(set) var pauseCount = 0
    private(set) var stopCount = 0
    private(set) var releaseCount = 0
    private(set) var unloadCount = 0
    private(set) var seekTargets: [TimeInterval] = []
    private(set) var recordedRates: [Float] = []
    private(set) var recordedTransposeEnabled: [Bool] = []
    private(set) var recordedTransposes: [PitchTranspose] = []
    private(set) var recordedLoopRanges: [AudioFileLoopRange?] = []
    private(set) var recordedOutputDeviceSelections: [AudioOutputDeviceSelection] = []
    var nextLoadError: AudioFilePlaybackError?
    var nextPlayError: AudioFilePlaybackError?
    var nextUpdateDSPConfigurationError: AudioFilePlaybackError?
    var onLifecycleEvent: (@Sendable (String) -> Void)?
    var metadataToLoad = MockFilePlaybackBackend.makeMetadata()

    static func makeMetadata(
        name: String = "sample.wav",
        duration: TimeInterval = 10,
        sampleRate: Double = 48_000,
        channelCount: Int = 2
    ) -> AudioFileMetadata {
        AudioFileMetadata(
            url: URL(fileURLWithPath: "/tmp/\(name)"),
            fileName: name,
            duration: duration,
            sampleRate: sampleRate,
            channelCount: channelCount,
            frameCount: AVAudioFramePosition(duration * sampleRate),
            formatLabel: URL(fileURLWithPath: name).pathExtension.uppercased()
        )
    }

    var state: AudioFilePlaybackState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    /// Whether an in-memory playback graph is currently retained (matches `AVAudioFilePlaybackBackend`).
    var hasActivePlaybackGraph: Bool {
        lock.lock()
        defer { lock.unlock() }
        return playbackGraphActive
    }

    var currentTime: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return position
    }

    var playbackRate: Float {
        lock.lock()
        defer { lock.unlock() }
        return rate
    }

    var isPitchTransposeEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return transposeEnabled
    }

    var pitchTranspose: PitchTranspose {
        lock.lock()
        defer { lock.unlock() }
        return transpose
    }

    var loopRange: AudioFileLoopRange? {
        lock.lock()
        defer { lock.unlock() }
        return activeLoopRange
    }

    var dspConfiguration: DSPConfiguration {
        lock.lock()
        defer { lock.unlock() }
        return currentDSPConfiguration
    }

    var outputDeviceSelection: AudioOutputDeviceSelection {
        lock.lock()
        defer { lock.unlock() }
        return currentOutputDeviceSelection
    }

    func setOutputDeviceSelection(_ selection: AudioOutputDeviceSelection) {
        lock.lock()
        currentOutputDeviceSelection = selection
        recordedOutputDeviceSelections.append(selection)
        lock.unlock()
    }

    var latencyMetrics: FilePlaybackLatencyMetrics? {
        lock.lock()
        defer { lock.unlock() }
        guard currentState.isPlaying else {
            return nil
        }
        let sampleRate = currentState.loadedFile?.sampleRate ?? 48_000.0
        let isBypassed = AudioFilePlaybackSpeed.isDefault(rate) && !transposeEnabled
        return AudioLatencyCalculator.filePlaybackMetrics(
            fftSize: currentDSPConfiguration.fftSize,
            sampleRate: sampleRate,
            dspLatencySeconds: currentDSPConfiguration.latencySeconds(at: sampleRate),
            timePitchLatencySeconds: isBypassed ? 0.0 : 0.09,
            isTimePitchBypassed: isBypassed,
            outputPresentationLatencySeconds: 0.005
        )
    }

    func updateDSPConfiguration(_ configuration: DSPConfiguration) throws {
        guard configuration.supportsPerfectReconstruction else {
            throw AudioFilePlaybackError.engineSetupFailed(
                description:
                    "Invalid DSP configuration (fftSize: \(configuration.fftSize), hopSize: \(configuration.hopSize))"
            )
        }
        lock.lock()
        if let error = nextUpdateDSPConfigurationError {
            nextUpdateDSPConfigurationError = nil
            var stateToEmit: AudioFilePlaybackState?
            if currentState.isPlaying, let file = currentState.loadedFile {
                playbackGraphActive = false
                let stopped = AudioFilePlaybackState.stopped(file: file)
                currentState = stopped
                stateToEmit = stopped
            }
            let handler = handler
            lock.unlock()
            if let stateToEmit {
                handler?(.stateChanged(stateToEmit))
            }
            throw error
        }
        guard configuration != currentDSPConfiguration else {
            lock.unlock()
            return
        }
        currentDSPConfiguration = configuration
        if !currentState.isPlaying {
            playbackGraphActive = false
        }
        lock.unlock()
    }

    var hasEventHandler: Bool {
        lock.lock()
        defer { lock.unlock() }
        return handler != nil
    }

    func setEventHandler(_ handler: (@Sendable (AudioFilePlaybackEvent) -> Void)?) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    func emit(_ event: AudioFilePlaybackEvent) {
        lock.lock()
        let handler = handler
        lock.unlock()
        handler?(event)
    }

    func setPosition(_ time: TimeInterval) {
        lock.lock()
        position = time
        lock.unlock()
    }

    func loadFile(at url: URL) throws -> AudioFileMetadata {
        lock.lock()
        loadCount += 1
        if let error = nextLoadError {
            nextLoadError = nil
            lock.unlock()
            throw error
        }
        var metadata = metadataToLoad
        metadata = AudioFileMetadata(
            url: url,
            fileName: url.lastPathComponent,
            duration: metadata.duration,
            sampleRate: metadata.sampleRate,
            channelCount: metadata.channelCount,
            frameCount: metadata.frameCount,
            formatLabel: AudioFileMetadata.formatLabel(for: url)
        )
        position = 0
        activeLoopRange = nil
        playbackGraphActive = false
        currentState = .stopped(file: metadata)
        let handler = handler
        lock.unlock()
        handler?(.stateChanged(.stopped(file: metadata)))
        return metadata
    }

    func play() throws {
        lock.lock()
        playCount += 1
        if let error = nextPlayError {
            nextPlayError = nil
            playbackGraphActive = false
            var stateToEmit: AudioFilePlaybackState?
            if let file = currentState.loadedFile {
                let stopped = AudioFilePlaybackState.stopped(file: file)
                if currentState != stopped {
                    currentState = stopped
                    stateToEmit = stopped
                }
            }
            let handler = handler
            lock.unlock()
            if let stateToEmit {
                handler?(.stateChanged(stateToEmit))
            }
            throw error
        }
        guard let file = currentState.loadedFile else {
            lock.unlock()
            throw AudioFilePlaybackError.noFileLoaded
        }
        playbackGraphActive = true
        currentState = .playing(file: file, outputDevice: nil)
        let handler = handler
        let lifecycle = onLifecycleEvent
        lock.unlock()
        lifecycle?("file.play")
        handler?(.stateChanged(.playing(file: file, outputDevice: nil)))
    }

    func pause() {
        lock.lock()
        pauseCount += 1
        guard case .playing(let file, _) = currentState else {
            lock.unlock()
            return
        }
        currentState = .paused(file: file)
        let handler = handler
        lock.unlock()
        handler?(.stateChanged(.paused(file: file)))
    }

    func stop() {
        lock.lock()
        stopCount += 1
        guard let file = currentState.loadedFile else {
            lock.unlock()
            return
        }
        position = 0
        currentState = .stopped(file: file)
        let handler = handler
        lock.unlock()
        handler?(.stateChanged(.stopped(file: file)))
    }

    func seek(to time: TimeInterval) throws {
        lock.lock()
        guard let file = currentState.loadedFile else {
            lock.unlock()
            throw AudioFilePlaybackError.noFileLoaded
        }
        seekTargets.append(time)
        position = min(max(time, 0), file.duration)
        lock.unlock()
    }

    func setPlaybackRate(_ newRate: Float) {
        let clamped = AudioFilePlaybackSpeed.clamped(newRate)
        lock.lock()
        rate = clamped
        recordedRates.append(clamped)
        lock.unlock()
    }

    func setPitchTransposeEnabled(_ isEnabled: Bool) {
        lock.lock()
        transposeEnabled = isEnabled
        recordedTransposeEnabled.append(isEnabled)
        lock.unlock()
    }

    func setPitchTranspose(_ newTranspose: PitchTranspose) {
        let sanitized = PitchTranspose(semitones: newTranspose.semitones)
        lock.lock()
        transpose = sanitized
        recordedTransposes.append(sanitized)
        lock.unlock()
    }

    func setLoopRange(_ range: AudioFileLoopRange?) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let range else {
            activeLoopRange = nil
            recordedLoopRanges.append(nil)
            return
        }
        guard let file = currentState.loadedFile else {
            throw AudioFilePlaybackError.noFileLoaded
        }
        let validated: AudioFileLoopRange
        do {
            validated = try AudioFileLoopRange(start: range.start, end: range.end, fileDuration: file.duration)
        } catch {
            throw AudioFilePlaybackError.wrap(error)
        }
        activeLoopRange = validated
        recordedLoopRanges.append(validated)
    }

    func releasePlaybackResources() {
        lock.lock()
        releaseCount += 1
        playbackGraphActive = false
        let lifecycle = onLifecycleEvent
        guard let file = currentState.loadedFile else {
            lock.unlock()
            lifecycle?("file.release")
            return
        }
        let wasStopped: Bool
        if case .stopped = currentState {
            wasStopped = true
        } else {
            wasStopped = false
        }
        currentState = .stopped(file: file)
        let handler = handler
        lock.unlock()
        lifecycle?("file.release")
        if !wasStopped {
            handler?(.stateChanged(.stopped(file: file)))
        }
    }

    func unloadFile() {
        lock.lock()
        unloadCount += 1
        playbackGraphActive = false
        position = 0
        activeLoopRange = nil
        let changed = currentState != .idle
        currentState = .idle
        let handler = handler
        lock.unlock()
        if changed {
            handler?(.stateChanged(.idle))
        }
    }
}
