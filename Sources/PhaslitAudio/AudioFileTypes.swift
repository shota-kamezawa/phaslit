import AVFAudio
import Foundation

/// Metadata describing a successfully opened local audio file.
public struct AudioFileMetadata: Equatable, Sendable {
    public let url: URL
    public let fileName: String
    public let duration: TimeInterval
    public let sampleRate: Double
    public let channelCount: Int
    public let frameCount: AVAudioFramePosition
    /// Uppercased path extension (for example `WAV`), or `AUDIO` when the file has no extension.
    public let formatLabel: String

    public init(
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
    public static func formatLabel(for url: URL) -> String {
        let pathExtension = url.pathExtension
        return pathExtension.isEmpty ? "AUDIO" : pathExtension.uppercased()
    }
}

/// Errors that can occur while loading or playing a local audio file.
public enum AudioFilePlaybackError: Error, LocalizedError, Sendable, Equatable {
    case fileNotFound(fileName: String)
    case unsupportedFormat(fileName: String, reason: String)
    case emptyAudioFile(fileName: String)
    case invalidAudioFormat(description: String)
    case noFileLoaded
    case engineSetupFailed(description: String)
    case playbackStartFailed(description: String)
    case seekFailed(description: String)

    /// Wraps any thrown `Error` into an `AudioFilePlaybackError` while preserving existing values.
    public static func wrap(_ error: any Error) -> AudioFilePlaybackError {
        if let playbackError = error as? AudioFilePlaybackError {
            return playbackError
        }
        return .engineSetupFailed(description: error.localizedDescription)
    }

    public var errorDescription: String? {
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
        case .engineSetupFailed(let description):
            return "オーディオエンジンの準備に失敗しました（\(description)）。"
        case .playbackStartFailed(let description):
            return "音声ファイルの再生を開始できませんでした（\(description)）。"
        case .seekFailed(let description):
            return "再生位置の移動に失敗しました（\(description)）。"
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .fileNotFound:
            return "ファイルが移動または削除されていないか確認し、もう一度選択してください。"
        case .unsupportedFormat, .emptyAudioFile, .invalidAudioFormat:
            return "WAV / MP3 / M4A / AIFF / FLAC などの音声ファイルを選択してください。"
        case .noFileLoaded:
            return "音声ファイルを選択またはドロップしてください。"
        case .engineSetupFailed, .playbackStartFailed:
            return "出力デバイスの接続状態を確認のうえ、もう一度お試しください。問題が続く場合はアプリを再起動してください。"
        case .seekFailed:
            return "もう一度お試しください。"
        }
    }
}

/// Playback state of the local audio file engine.
public enum AudioFilePlaybackState: Equatable, Sendable {
    case idle
    case stopped(file: AudioFileMetadata)
    case playing(file: AudioFileMetadata, outputDevice: AudioOutputDevice?)
    case paused(file: AudioFileMetadata)

    public var isPlaying: Bool {
        if case .playing = self {
            return true
        }
        return false
    }

    public var isPaused: Bool {
        if case .paused = self {
            return true
        }
        return false
    }

    /// Returns `true` while the engine is actively rendering audio.
    public var isActive: Bool {
        isPlaying
    }

    public var loadedFile: AudioFileMetadata? {
        switch self {
        case .idle:
            return nil
        case .stopped(let file), .playing(let file, _), .paused(let file):
            return file
        }
    }
}

/// Asynchronous lifecycle notifications emitted by `AudioFilePlaybackEngine`.
public enum AudioFilePlaybackEvent: Equatable, Sendable {
    case stateChanged(AudioFilePlaybackState)
    case playbackFinished(file: AudioFileMetadata)
    case outputDeviceReconfigured(outputDevice: AudioOutputDevice)
    case playbackError(AudioFilePlaybackError)
}

/// Backend that loads and plays a single local audio file through the DSP graph.
public protocol AudioFilePlaybackBackend: AnyObject, Sendable {
    var state: AudioFilePlaybackState { get }
    /// Current playback position in seconds, clamped to `0...duration`.
    var currentTime: TimeInterval { get }

    func setEventHandler(_ handler: (@Sendable (AudioFilePlaybackEvent) -> Void)?)
    /// Validates and loads `url`. A failure leaves any previously loaded file untouched.
    func loadFile(at url: URL) throws -> AudioFileMetadata
    func play() throws
    func pause()
    /// Stops playback, rewinds to the start, and keeps the file loaded.
    func stop()
    func seek(to time: TimeInterval) throws
    /// Stops playback and releases audio I/O resources while keeping the loaded file metadata.
    func releasePlaybackResources()
    /// Stops everything and releases the file and engine, returning to `.idle`.
    func unloadFile()
}
