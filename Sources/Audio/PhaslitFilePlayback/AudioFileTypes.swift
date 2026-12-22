import AVFAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP

/// Metadata describing a successfully opened local audio file.
package struct AudioFileMetadata: Equatable, Sendable {
    package let url: URL
    package let fileName: String
    package let duration: TimeInterval
    package let sampleRate: Double
    package let channelCount: Int
    package let frameCount: AVAudioFramePosition
    /// Uppercased path extension (for example `WAV`), or `AUDIO` when the file has no extension.
    package let formatLabel: String

    package init(
        url: URL,
        fileName: String,
        duration: TimeInterval,
        sampleRate: Double,
        channelCount: Int,
        frameCount: AVAudioFramePosition,
        formatLabel: String
    ) {
        self.url = url
        self.fileName = fileName
        self.duration = duration
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.frameCount = frameCount
        self.formatLabel = formatLabel
    }

    /// Returns the display format label for `url` (uppercased extension or `AUDIO`).
    package static func formatLabel(for url: URL) -> String {
        let pathExtension = url.pathExtension
        return pathExtension.isEmpty ? "AUDIO" : pathExtension.uppercased()
    }
}

/// Playback speed constraints and sanitization helpers for local audio file playback.
package enum AudioFilePlaybackSpeed {
    package static let minRate: Float = 0.5
    package static let maxRate: Float = 1.5
    package static let defaultRate: Float = 1.0
    package static let range: ClosedRange<Float> = minRate...maxRate
    package static let step: Float = 0.05
    package static let presets: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5]

    private static let unityTolerance: Float = 1e-4

    /// Clamps `rate` into `range`, falling back to `defaultRate` for non-finite values.
    package static func clamped(_ rate: Float) -> Float {
        guard rate.isFinite else {
            return defaultRate
        }
        let clampedValue = min(max(rate, minRate), maxRate)
        if abs(clampedValue - defaultRate) < unityTolerance {
            return defaultRate
        }
        return clampedValue
    }

    /// Returns `true` when `rate` is effectively `1.0x`.
    package static func isDefault(_ rate: Float) -> Bool {
        abs(clamped(rate) - defaultRate) < unityTolerance
    }

    /// Steps `rate` by `delta`, snapped cleanly to `step` increments within `range`.
    package static func stepped(_ rate: Float, by delta: Float, step: Float = AudioFilePlaybackSpeed.step) -> Float {
        let base = clamped(rate)
        guard delta.isFinite, step.isFinite, step > 0 else {
            return base
        }
        let next = ((base + delta) / step).rounded() * step
        return clamped(next)
    }
}

/// Validation errors for A-B loop endpoints and ranges.
package enum AudioFileLoopError: Error, LocalizedError, Equatable, Sendable {
    case nonFiniteTime
    case outOfBounds(start: TimeInterval, end: TimeInterval, duration: TimeInterval)
    case invertedRange(start: TimeInterval, end: TimeInterval)
    case rangeTooShort(duration: TimeInterval, minimumDuration: TimeInterval)
    case incompleteEndpoints

    package var errorDescription: String? {
        switch self {
        case .nonFiniteTime:
            return "A-B ループの再生位置が不正です。"
        case .outOfBounds:
            return "A-B ループの区間が音声ファイルの長さを超えています。"
        case .invertedRange:
            return "B 点は A 点より後の再生位置に設定してください。"
        case .rangeTooShort(_, let minimumDuration):
            let formatted = String(format: "%.2f", minimumDuration)
            return "A-B ループの区間は \(formatted) 秒以上に設定してください。"
        case .incompleteEndpoints:
            return "A 点と B 点の両方を設定してからループを有効にしてください。"
        }
    }

    package var recoverySuggestion: String? {
        switch self {
        case .nonFiniteTime, .outOfBounds:
            return "音声ファイルの範囲内の再生位置を指定してください。"
        case .invertedRange:
            return "再生位置を A 点より後ろへ移動してから B 点を設定してください。"
        case .rangeTooShort:
            return "A 点と B 点の間隔をもう少し広げてください。"
        case .incompleteEndpoints:
            return "先に A 点と B 点を設定してください。"
        }
    }
}

/// Validated A-B loop interval (`0 <= start < end <= fileDuration`) in seconds.
package struct AudioFileLoopRange: Equatable, Hashable, Sendable {
    /// Minimum allowed loop length in seconds to prevent degenerate or audible buzz loops.
    package static let minimumDuration: TimeInterval = 0.05

    private static let boundTolerance: TimeInterval = 1e-6

    package let start: TimeInterval
    package let end: TimeInterval

    package var duration: TimeInterval {
        end - start
    }

    package init(
        start: TimeInterval,
        end: TimeInterval,
        fileDuration: TimeInterval,
        minimumDuration: TimeInterval = AudioFileLoopRange.minimumDuration
    ) throws(AudioFileLoopError) {
        guard start.isFinite, end.isFinite, fileDuration.isFinite, fileDuration > 0,
            minimumDuration.isFinite, minimumDuration > 0
        else {
            throw .nonFiniteTime
        }
        guard start >= -Self.boundTolerance, end <= fileDuration + Self.boundTolerance,
            start <= fileDuration + Self.boundTolerance, end >= -Self.boundTolerance
        else {
            throw .outOfBounds(start: start, end: end, duration: fileDuration)
        }
        let clampedStart = min(max(start, 0), fileDuration)
        let clampedEnd = min(max(end, 0), fileDuration)
        guard clampedStart < clampedEnd else {
            throw .invertedRange(start: clampedStart, end: clampedEnd)
        }
        let span = clampedEnd - clampedStart
        guard span + 1e-9 >= minimumDuration else {
            throw .rangeTooShort(duration: span, minimumDuration: minimumDuration)
        }
        self.start = clampedStart
        self.end = clampedEnd
    }
}

/// Editable A-B loop state tracking endpoints and enabled toggle prior to / during playback.
package struct AudioFileLoopState: Equatable, Hashable, Sendable {
    package var pointA: TimeInterval?
    package var pointB: TimeInterval?
    package var isEnabled: Bool

    package init(pointA: TimeInterval? = nil, pointB: TimeInterval? = nil, isEnabled: Bool = false) {
        self.pointA = pointA
        self.pointB = pointB
        self.isEnabled = isEnabled
    }

    package var hasAnyPoint: Bool {
        pointA != nil || pointB != nil
    }

    /// Returns the validated loop range when both endpoints form a valid interval, regardless of `isEnabled`.
    package func configuredRange(
        fileDuration: TimeInterval,
        minimumDuration: TimeInterval = AudioFileLoopRange.minimumDuration
    ) -> AudioFileLoopRange? {
        guard let pointA, let pointB else {
            return nil
        }
        return try? AudioFileLoopRange(
            start: pointA,
            end: pointB,
            fileDuration: fileDuration,
            minimumDuration: minimumDuration
        )
    }

    /// Returns the validated loop range only when looping is enabled and both endpoints are valid.
    package func activeRange(
        fileDuration: TimeInterval,
        minimumDuration: TimeInterval = AudioFileLoopRange.minimumDuration
    ) -> AudioFileLoopRange? {
        guard isEnabled else {
            return nil
        }
        return configuredRange(fileDuration: fileDuration, minimumDuration: minimumDuration)
    }

    /// Sets point A to `time` (clamped to `0...fileDuration`).
    ///
    /// If an existing point B would become invalid (`A + minimumDuration > B`), point B is cleared and looping is
    /// disabled so the user can smoothly mark a new phrase starting later in the track.
    package mutating func setPointA(
        _ time: TimeInterval,
        fileDuration: TimeInterval,
        minimumDuration: TimeInterval = AudioFileLoopRange.minimumDuration
    ) throws(AudioFileLoopError) {
        guard time.isFinite, fileDuration.isFinite, fileDuration > 0, minimumDuration.isFinite, minimumDuration > 0
        else {
            throw .nonFiniteTime
        }
        let clamped = min(max(time, 0), fileDuration)
        if clamped + minimumDuration > fileDuration + 1e-9 {
            throw .rangeTooShort(duration: max(0, fileDuration - clamped), minimumDuration: minimumDuration)
        }
        pointA = clamped
        if let existingB = pointB {
            if (try? AudioFileLoopRange(
                start: clamped,
                end: existingB,
                fileDuration: fileDuration,
                minimumDuration: minimumDuration
            )) == nil {
                pointB = nil
                isEnabled = false
            }
        }
    }

    /// Sets point B to `time` (clamped to `0...fileDuration`).
    ///
    /// When point A is already set, validates `A < B` and automatically enables looping on success.
    package mutating func setPointB(
        _ time: TimeInterval,
        fileDuration: TimeInterval,
        minimumDuration: TimeInterval = AudioFileLoopRange.minimumDuration
    ) throws(AudioFileLoopError) {
        guard time.isFinite, fileDuration.isFinite, fileDuration > 0, minimumDuration.isFinite, minimumDuration > 0
        else {
            throw .nonFiniteTime
        }
        let clamped = min(max(time, 0), fileDuration)
        if let existingA = pointA {
            let validated = try AudioFileLoopRange(
                start: existingA,
                end: clamped,
                fileDuration: fileDuration,
                minimumDuration: minimumDuration
            )
            pointA = validated.start
            pointB = validated.end
            isEnabled = true
        } else {
            guard clamped + 1e-9 >= minimumDuration else {
                throw .rangeTooShort(duration: clamped, minimumDuration: minimumDuration)
            }
            pointB = clamped
            isEnabled = false
        }
    }

    /// Nudges point A by `delta` seconds while respecting `0` and `pointB - minimumDuration`.
    package mutating func nudgePointA(
        by delta: TimeInterval,
        fileDuration: TimeInterval,
        minimumDuration: TimeInterval = AudioFileLoopRange.minimumDuration
    ) throws(AudioFileLoopError) {
        guard let existingA = pointA else {
            return
        }
        guard delta.isFinite, fileDuration.isFinite, fileDuration > 0, minimumDuration.isFinite, minimumDuration > 0
        else {
            throw .nonFiniteTime
        }
        let upperBound: TimeInterval
        if let existingB = pointB {
            upperBound = max(0, existingB - minimumDuration)
        } else {
            upperBound = max(0, fileDuration - minimumDuration)
        }
        let nextA = min(max(existingA + delta, 0), upperBound)
        if let existingB = pointB {
            let validated = try AudioFileLoopRange(
                start: nextA,
                end: existingB,
                fileDuration: fileDuration,
                minimumDuration: minimumDuration
            )
            pointA = validated.start
        } else {
            pointA = nextA
        }
    }

    /// Nudges point B by `delta` seconds while respecting `pointA + minimumDuration` and `fileDuration`.
    package mutating func nudgePointB(
        by delta: TimeInterval,
        fileDuration: TimeInterval,
        minimumDuration: TimeInterval = AudioFileLoopRange.minimumDuration
    ) throws(AudioFileLoopError) {
        guard let existingB = pointB else {
            return
        }
        guard delta.isFinite, fileDuration.isFinite, fileDuration > 0, minimumDuration.isFinite, minimumDuration > 0
        else {
            throw .nonFiniteTime
        }
        let lowerBound: TimeInterval
        if let existingA = pointA {
            lowerBound = min(fileDuration, existingA + minimumDuration)
        } else {
            lowerBound = min(fileDuration, minimumDuration)
        }
        let nextB = min(max(existingB + delta, lowerBound), fileDuration)
        if let existingA = pointA {
            let validated = try AudioFileLoopRange(
                start: existingA,
                end: nextB,
                fileDuration: fileDuration,
                minimumDuration: minimumDuration
            )
            pointB = validated.end
        } else {
            pointB = nextB
        }
    }

    /// Enables or disables looping, validating the A-B range when turning looping on.
    package mutating func setEnabled(
        _ enabled: Bool,
        fileDuration: TimeInterval,
        minimumDuration: TimeInterval = AudioFileLoopRange.minimumDuration
    ) throws(AudioFileLoopError) {
        guard enabled else {
            isEnabled = false
            return
        }
        guard let existingA = pointA, let existingB = pointB else {
            throw .incompleteEndpoints
        }
        let validated = try AudioFileLoopRange(
            start: existingA,
            end: existingB,
            fileDuration: fileDuration,
            minimumDuration: minimumDuration
        )
        pointA = validated.start
        pointB = validated.end
        isEnabled = true
    }

    /// Resets both endpoints and disables looping.
    package mutating func clear() {
        pointA = nil
        pointB = nil
        isEnabled = false
    }
}

/// Errors that can occur while loading or playing a local audio file.
package enum AudioFilePlaybackError: Error, LocalizedError, Sendable, Equatable {
    case fileNotFound(fileName: String)
    case unsupportedFormat(fileName: String, reason: String)
    case emptyAudioFile(fileName: String)
    case invalidAudioFormat(description: String)
    case noFileLoaded
    case invalidLoopRange(AudioFileLoopError)
    case engineSetupFailed(description: String)
    case playbackStartFailed(description: String)
    case seekFailed(description: String)

    /// Wraps any thrown `Error` into an `AudioFilePlaybackError` while preserving existing values.
    package static func wrap(_ error: any Error) -> AudioFilePlaybackError {
        if let playbackError = error as? AudioFilePlaybackError {
            return playbackError
        }
        if let loopError = error as? AudioFileLoopError {
            return .invalidLoopRange(loopError)
        }
        return .engineSetupFailed(description: error.localizedDescription)
    }

    package var errorDescription: String? {
        switch self {
        case .fileNotFound(let fileName):
            return "音声ファイル「\(fileName)」が見つかりません。"
        case .unsupportedFormat(let fileName, let reason):
            return "「\(fileName)」は再生できない形式です（\(reason)）。"
        case .emptyAudioFile(let fileName):
            return "「\(fileName)」には再生できる音声データがありません。"
        case .invalidAudioFormat(let description):
            return "未対応のオーディオフォーマットです（\(description)）。"
        case .noFileLoaded:
            return "再生する音声ファイルが読み込まれていません。"
        case .invalidLoopRange(let loopError):
            return loopError.errorDescription
        case .engineSetupFailed(let description):
            return "オーディオエンジンの準備に失敗しました（\(description)）。"
        case .playbackStartFailed(let description):
            return "音声ファイルの再生を開始できませんでした（\(description)）。"
        case .seekFailed(let description):
            return "再生位置の移動に失敗しました（\(description)）。"
        }
    }

    package var recoverySuggestion: String? {
        switch self {
        case .fileNotFound:
            return "ファイルが移動または削除されていないか確認し、もう一度選択してください。"
        case .unsupportedFormat, .emptyAudioFile, .invalidAudioFormat:
            return "WAV / MP3 / M4A / AIFF / FLAC などの音声ファイルを選択してください。"
        case .noFileLoaded:
            return "音声ファイルを選択またはドロップしてください。"
        case .invalidLoopRange(let loopError):
            return loopError.recoverySuggestion
        case .engineSetupFailed, .playbackStartFailed:
            return "出力デバイスの接続状態を確認のうえ、もう一度お試しください。問題が続く場合はアプリを再起動してください。"
        case .seekFailed:
            return "もう一度お試しください。"
        }
    }
}

/// Playback state of the local audio file engine.
package enum AudioFilePlaybackState: Equatable, Sendable {
    case idle
    case stopped(file: AudioFileMetadata)
    case playing(file: AudioFileMetadata, outputDevice: AudioOutputDevice?)
    case paused(file: AudioFileMetadata)

    package var isPlaying: Bool {
        if case .playing = self {
            return true
        }
        return false
    }

    package var isPaused: Bool {
        if case .paused = self {
            return true
        }
        return false
    }

    /// Returns `true` while the engine is actively rendering audio.
    package var isActive: Bool {
        isPlaying
    }

    package var loadedFile: AudioFileMetadata? {
        switch self {
        case .idle:
            return nil
        case .stopped(let file), .playing(let file, _), .paused(let file):
            return file
        }
    }

    package var activeOutputDevice: AudioOutputDevice? {
        if case .playing(_, let outputDevice) = self {
            return outputDevice
        }
        return nil
    }
}

/// Asynchronous lifecycle notifications emitted by `AudioFilePlaybackEngine`.
package enum AudioFilePlaybackEvent: Equatable, Sendable {
    case stateChanged(AudioFilePlaybackState)
    case playbackFinished(file: AudioFileMetadata)
    case outputDeviceReconfigured(outputDevice: AudioOutputDevice)
    /// Emitted when an explicitly selected output device was unavailable at start or unplugged during playback
    /// and playback automatically fell back to the system default output device.
    case outputDeviceFallbackToSystemDefault(
        unavailableDeviceUID: String?,
        fallbackDevice: AudioOutputDevice
    )
    case playbackError(AudioFilePlaybackError)
}

/// Backend that loads and plays a single local audio file through the DSP graph.
package protocol AudioFilePlaybackBackend: AnyObject, Sendable {
    var state: AudioFilePlaybackState { get }
    /// Current playback position in seconds, clamped to `0...duration`.
    var currentTime: TimeInterval { get }
    /// Pitch-preserving playback rate clamped to `AudioFilePlaybackSpeed.range`.
    var playbackRate: Float { get }
    /// Pitch transposition clamped to `PitchTranspose.semitoneRange` (±12 semitones).
    var pitchTranspose: PitchTranspose { get }
    /// Whether pitch transposition is currently enabled (`false` = bypassed at `1.0x`, `0` cents otherwise).
    var isPitchTransposeEnabled: Bool { get }
    /// Active A-B loop interval, or `nil` when looping is disabled.
    var loopRange: AudioFileLoopRange? { get }
    /// Active STFT / DSP configuration used by the playback graph.
    var dspConfiguration: DSPConfiguration { get }
    /// Active output device selection (defaults to `.systemDefault`).
    var outputDeviceSelection: AudioOutputDeviceSelection { get }
    /// Current output pipeline latency metrics, or `nil` when playback is inactive.
    var latencyMetrics: FilePlaybackLatencyMetrics? { get }

    func setEventHandler(_ handler: (@Sendable (AudioFilePlaybackEvent) -> Void)?)
    /// Validates and loads `url`. A failure leaves any previously loaded file untouched.
    func loadFile(at url: URL) throws -> AudioFileMetadata
    func play() throws
    func pause()
    /// Stops playback, rewinds to the start, and keeps the file loaded.
    func stop()
    func seek(to time: TimeInterval) throws
    /// Updates playback speed while preserving pitch. Values outside `AudioFilePlaybackSpeed.range` are clamped.
    func setPlaybackRate(_ rate: Float)
    /// Updates pitch transposition independently of playback speed.
    func setPitchTranspose(_ transpose: PitchTranspose)
    /// Enables or disables pitch transposition while preserving the configured semitone offset.
    func setPitchTransposeEnabled(_ enabled: Bool)
    /// Applies or clears (`nil`) the active A-B loop interval.
    func setLoopRange(_ range: AudioFileLoopRange?) throws
    /// Updates the STFT / DSP configuration and reinitializes the audio graph safely if active.
    func updateDSPConfiguration(_ configuration: DSPConfiguration) throws
    /// Updates the target output device selection while preserving playback state, position, loop, speed, and transpose.
    func setOutputDeviceSelection(_ selection: AudioOutputDeviceSelection)
    /// Stops playback and releases audio I/O resources while keeping the loaded file metadata.
    func releasePlaybackResources()
    /// Stops everything and releases the file and engine, returning to `.idle`.
    func unloadFile()
}

extension AudioFilePlaybackBackend {
    package var pitchTranspose: PitchTranspose {
        .zero
    }

    package var isPitchTransposeEnabled: Bool {
        false
    }

    package var dspConfiguration: DSPConfiguration {
        DSPConfiguration()
    }

    package var outputDeviceSelection: AudioOutputDeviceSelection {
        .systemDefault
    }

    package var latencyMetrics: FilePlaybackLatencyMetrics? {
        nil
    }

    package func setPitchTranspose(_ transpose: PitchTranspose) {}

    package func setPitchTransposeEnabled(_ enabled: Bool) {}

    package func updateDSPConfiguration(_ configuration: DSPConfiguration) throws {}

    package func setOutputDeviceSelection(_ selection: AudioOutputDeviceSelection) {}
}
