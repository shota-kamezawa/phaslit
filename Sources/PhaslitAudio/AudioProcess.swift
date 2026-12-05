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
    public let sampleRate: Double
    public let transportType: AudioDeviceTransportType

    public init(
        id: AudioDeviceID,
        uid: String,
        name: String,
        sampleRate: Double = 0,
        transportType: AudioDeviceTransportType = .other
    ) {
        self.id = id
        self.uid = uid
        self.name = name
        self.sampleRate = sampleRate
        self.transportType = transportType
    }
}

/// Reason why an active capture session is being reinitialized.
public enum AudioReconfigurationReason: Equatable, Sendable {
    case defaultOutputDeviceChanged
    case sampleRateChanged(previous: Double, current: Double)
    case outputDeviceDisconnected
    case streamConfigurationChanged
    case dspConfigurationChanged
}

/// Current operational state of the passthrough engine.
public enum AudioEngineState: Equatable, Sendable {
    case stopped
    case running(source: AudioCaptureSource, outputDevice: AudioOutputDevice)
    case reconfiguring(source: AudioCaptureSource, reason: AudioReconfigurationReason)

    public var isRunning: Bool {
        switch self {
        case .running:
            return true
        case .stopped, .reconfiguring:
            return false
        }
    }

    public var isReconfiguring: Bool {
        switch self {
        case .reconfiguring:
            return true
        case .stopped, .running:
            return false
        }
    }

    /// Returns `true` when the engine owns an active session or is automatically recovering one.
    public var isActive: Bool {
        switch self {
        case .running, .reconfiguring:
            return true
        case .stopped:
            return false
        }
    }
}

/// Asynchronous lifecycle notifications emitted by `ProcessTapAudioEngine`.
public enum AudioEngineEvent: Equatable, Sendable {
    case stateChanged(AudioEngineState)
    case reconfigured(reason: AudioReconfigurationReason, outputDevice: AudioOutputDevice)
    case reconfigurationFailed(reason: AudioReconfigurationReason, error: AudioCaptureError)
    case targetProcessTerminated(AudioProcess)
}
