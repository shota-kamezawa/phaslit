import AVFAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP

@testable import PhaslitFilePlayback

/// Thread-safe collector for asynchronous `AudioFilePlaybackEvent`s.
final class AudioFileEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [AudioFilePlaybackEvent] = []

    var events: [AudioFilePlaybackEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func record(_ event: AudioFilePlaybackEvent) {
        lock.lock()
        storage.append(event)
        lock.unlock()
    }

    var finishedCount: Int {
        events.filter {
            if case .playbackFinished = $0 { return true }
            return false
        }.count
    }
}

/// Generates temporary audio files for tests.
enum TestAudioFile {
    enum Container {
        case wav
        case aiff
        case caf

        var pathExtension: String {
            switch self {
            case .wav: return "wav"
            case .aiff: return "aiff"
            case .caf: return "caf"
            }
        }
    }

    /// Sine tone description for one channel. `nil` frequency yields silence.
    struct Tone {
        var frequencyHz: Double?
        var amplitude: Float = 0.3
        /// Optional second frequency that replaces `frequencyHz` after `switchAtSeconds`.
        var secondFrequencyHz: Double?
        var switchAtSeconds: Double = 0
    }

    static func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("phaslit-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    static func write(
        in directory: URL,
        name: String = "tone",
        container: Container = .wav,
        sampleRate: Double = 48_000,
        duration: Double = 1.0,
        tones: [Tone],
        channelLayoutTag: AudioChannelLayoutTag? = nil
    ) throws -> URL {
        let url = directory.appendingPathComponent("\(name).\(container.pathExtension)")
        let channelCount = AVAudioChannelCount(tones.count)
        var settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: Int(channelCount),
            AVLinearPCMBitDepthKey: container == .aiff ? 16 : 32,
            AVLinearPCMIsFloatKey: container != .aiff,
            AVLinearPCMIsBigEndianKey: container == .aiff,
            AVLinearPCMIsNonInterleaved: false,
        ]

        let processingFormat: AVAudioFormat
        if let channelLayoutTag, let layout = AVAudioChannelLayout(layoutTag: channelLayoutTag) {
            processingFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                interleaved: false,
                channelLayout: layout
            )
            var rawLayout = AudioChannelLayout(
                mChannelLayoutTag: channelLayoutTag,
                mChannelBitmap: [],
                mNumberChannelDescriptions: 0,
                mChannelDescriptions: AudioChannelDescription()
            )
            settings[AVChannelLayoutKey] = withUnsafeBytes(of: &rawLayout) { Data($0) }
        } else if let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: channelCount,
            interleaved: false
        ) {
            processingFormat = format
        } else {
            throw AudioFilePlaybackError.invalidAudioFormat(description: "test format")
        }

        let frameCount = AVAudioFrameCount((duration * sampleRate).rounded())
        guard let buffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: frameCount),
            let channels = buffer.floatChannelData
        else {
            throw AudioFilePlaybackError.invalidAudioFormat(description: "test buffer")
        }
        buffer.frameLength = frameCount
        for (channelIndex, tone) in tones.enumerated() {
            for frame in 0..<Int(frameCount) {
                let time = Double(frame) / sampleRate
                var frequency = tone.frequencyHz
                if let second = tone.secondFrequencyHz, time >= tone.switchAtSeconds {
                    frequency = second
                }
                if let frequency {
                    channels[channelIndex][frame] = tone.amplitude * Float(sin(2 * Double.pi * frequency * time))
                } else {
                    channels[channelIndex][frame] = 0
                }
            }
        }

        do {
            let file = try AVAudioFile(
                forWriting: url,
                settings: settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            try file.write(from: buffer)
        }
        return url
    }
}

/// Single-frequency power estimators for DSP assertions.
enum ToneAnalysis {
    static func power(_ samples: [Float], sampleRate: Double, frequencyHz: Double, range: Range<Int>) -> Double {
        var sinSum = 0.0
        var cosSum = 0.0
        for index in range {
            let phase = 2 * Double.pi * frequencyHz * Double(index) / sampleRate
            let value = Double(samples[index])
            sinSum += value * sin(phase)
            cosSum += value * cos(phase)
        }
        let count = Double(range.count)
        let amplitude = 2 * (sinSum * sinSum + cosSum * cosSum).squareRoot() / count
        return amplitude * amplitude
    }

    static func decibels(_ power: Double, reference: Double) -> Double {
        10 * log10(max(power, 1e-20) / max(reference, 1e-20))
    }

    /// Averages Hann-windowed single-frequency power over contiguous `frameSize`-sample sub-windows.
    ///
    /// Robust to phase resets across loop boundaries and minor time-stretch frequency drift while
    /// keeping sidelobes well below -31 dB for nearby frequencies.
    static func meanFramePower(
        _ samples: [Float],
        sampleRate: Double,
        frequencyHz: Double,
        range: Range<Int>,
        frameSize: Int = 2_048
    ) -> Double {
        guard frameSize > 0, range.count >= frameSize else {
            return power(samples, sampleRate: sampleRate, frequencyHz: frequencyHz, range: range)
        }
        let invLength = 2.0 * Double.pi / Double(frameSize)
        var total = 0.0
        var count = 0
        var cursor = range.lowerBound
        while cursor + frameSize <= range.upperBound {
            var sinSum = 0.0
            var cosSum = 0.0
            var weightSum = 0.0
            for local in 0..<frameSize {
                let weight = 0.5 * (1.0 - cos(invLength * Double(local)))
                let sampleIndex = cursor + local
                let phase = 2.0 * Double.pi * frequencyHz * Double(sampleIndex) / sampleRate
                let value = Double(samples[sampleIndex]) * weight
                sinSum += value * sin(phase)
                cosSum += value * cos(phase)
                weightSum += weight
            }
            let amplitude = 2.0 * (sinSum * sinSum + cosSum * cosSum).squareRoot() / max(weightSum, 1e-12)
            total += amplitude * amplitude
            count += 1
            cursor += frameSize
        }
        return count > 0 ? total / Double(count) : 0.0
    }

    static func peak(_ samples: [Float], range: Range<Int>) -> Float {
        samples[range].reduce(0) { max($0, abs($1)) }
    }
}

/// Polls `condition` until it holds or `timeout` seconds elapse.
func waitUntil(timeout: TimeInterval = 3.0, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() {
            return true
        }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}

/// Scriptable in-memory file playback backend for coordinator and view model tests.
final class MockFilePlaybackBackend: AudioFilePlaybackBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var currentState: AudioFilePlaybackState = .idle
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
        lock.lock()
        currentDSPConfiguration = configuration
        lock.unlock()
    }

    func setOutputDeviceSelection(_ selection: AudioOutputDeviceSelection) {
        lock.lock()
        currentOutputDeviceSelection = selection
        recordedOutputDeviceSelections.append(selection)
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

    /// Simulates an asynchronous backend notification.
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
            lock.unlock()
            throw error
        }
        guard let file = currentState.loadedFile else {
            lock.unlock()
            throw AudioFilePlaybackError.noFileLoaded
        }
        currentState = .playing(file: file, outputDevice: nil)
        let handler = handler
        lock.unlock()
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
        guard let file = currentState.loadedFile else {
            lock.unlock()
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
        if !wasStopped {
            handler?(.stateChanged(.stopped(file: file)))
        }
    }

    func unloadFile() {
        lock.lock()
        unloadCount += 1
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
