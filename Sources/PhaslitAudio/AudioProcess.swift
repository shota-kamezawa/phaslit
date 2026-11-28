import CoreAudio
import Foundation

/// A Core Audio client process eligible for tapping.
public struct AudioProcess: Identifiable, Hashable, Sendable {
    public let id: AudioObjectID
    public let pid: pid_t
    public let bundleID: String?
    public let name: String
    public let isRunning: Bool
    public let isRunningOutput: Bool

    public init(
        id: AudioObjectID,
        pid: pid_t,
        bundleID: String?,
        name: String,
        isRunning: Bool,
        isRunningOutput: Bool
    ) {
        self.id = id
        self.pid = pid
        self.bundleID = bundleID
        self.name = name
        self.isRunning = isRunning
        self.isRunningOutput = isRunningOutput
    }
}

/// Target source to capture via Core Audio Process Tap.
public enum AudioCaptureSource: Hashable, Sendable {
    /// Captures all system audio while excluding the Phaslit process to prevent feedback loops.
    case systemAudio
    /// Captures audio from a specific Core Audio process.
    case process(AudioProcess)

    public var displayName: String {
        switch self {
        case .systemAudio:
            return "システム全体（Phaslit を除く）"
        case .process(let process):
            return process.name
        }
    }
}

/// Metadata describing an audio output device.
public struct AudioOutputDevice: Equatable, Sendable {
    public let id: AudioDeviceID
    public let uid: String
    public let name: String

    public init(id: AudioDeviceID, uid: String, name: String) {
        self.id = id
        self.uid = uid
        self.name = name
    }
}

/// Current operational state of the passthrough engine.
public enum AudioEngineState: Equatable, Sendable {
    case stopped
    case running(source: AudioCaptureSource, outputDevice: AudioOutputDevice)

    public var isRunning: Bool {
        switch self {
        case .stopped:
            return false
        case .running:
            return true
        }
    }
}
