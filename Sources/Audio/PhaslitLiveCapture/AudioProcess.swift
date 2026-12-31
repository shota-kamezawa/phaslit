import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitLocalization

/// A Core Audio client process eligible for tapping.
package struct AudioProcess: Identifiable, Hashable, Sendable {
    package let id: AudioObjectID
    package let pid: pid_t
    package let bundleID: String?
    package let name: String
    package let isRunning: Bool
    package let isRunningOutput: Bool

    package init(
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
package enum AudioCaptureSource: Hashable, Sendable {
    /// Captures all system audio while excluding the Phaslit process to prevent feedback loops.
    case systemAudio
    /// Captures audio from a specific Core Audio process.
    case process(AudioProcess)

    package var displayName: String {
        switch self {
        case .systemAudio:
            return PhaslitL10n.string("audio.source.systemAudio")
        case .process(let process):
            return process.name
        }
    }
}

/// Reason why an active capture session is being reinitialized.
package enum AudioReconfigurationReason: Equatable, Sendable {
    case defaultOutputDeviceChanged
    case outputDeviceSelectionChanged
    case sampleRateChanged(previous: Double, current: Double)
    case outputDeviceDisconnected
    case streamConfigurationChanged
    case dspConfigurationChanged
}

/// Current operational state of the passthrough engine.
package enum AudioEngineState: Equatable, Sendable {
    case stopped
    case running(source: AudioCaptureSource, outputDevice: AudioOutputDevice)
    case reconfiguring(source: AudioCaptureSource, reason: AudioReconfigurationReason)

    package var isRunning: Bool {
        switch self {
        case .running:
            return true
        case .stopped, .reconfiguring:
            return false
        }
    }

    package var isReconfiguring: Bool {
        switch self {
        case .reconfiguring:
            return true
        case .stopped, .running:
            return false
        }
    }

    /// Returns `true` when the engine owns an active session or is automatically recovering one.
    package var isActive: Bool {
        switch self {
        case .running, .reconfiguring:
            return true
        case .stopped:
            return false
        }
    }
}

/// Asynchronous lifecycle notifications emitted by `ProcessTapAudioEngine`.
package enum AudioEngineEvent: Equatable, Sendable {
    case stateChanged(AudioEngineState)
    case reconfigured(reason: AudioReconfigurationReason, outputDevice: AudioOutputDevice)
    case reconfigurationFailed(reason: AudioReconfigurationReason, error: AudioCaptureError)
    case targetProcessTerminated(AudioProcess)
    case outputDeviceFallbackToSystemDefault(unavailableDeviceUID: String?, fallbackDevice: AudioOutputDevice)
}
