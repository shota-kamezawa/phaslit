import CoreAudio
import Foundation
import PhaslitLocalization

/// Errors that can occur during Core Audio Process Tap capture and passthrough.
package enum AudioCaptureError: Error, LocalizedError, Sendable, Equatable {
    case permissionDenied(status: OSStatus?)
    case noDefaultOutputDevice
    case noDefaultInputDevice
    case outputDeviceUnavailable(name: String)
    case devicePropertyUnavailable(property: String, status: OSStatus)
    case selfProcessNotFound
    case processNotFound(AudioObjectID)
    case tapCreationFailed(status: OSStatus)
    case aggregateDeviceCreationFailed(status: OSStatus)
    case unsupportedAudioFormat(description: String)
    case ioProcCreationFailed(status: OSStatus)
    case ioStartFailed(status: OSStatus)
    case unexpected(description: String)

    /// Security framework `errAuthorizationDenied` status code (`-60005`).
    package static let authorizationDeniedStatus: OSStatus = -60_005

    /// Returns whether an `OSStatus` from `AudioHardwareCreateProcessTap` indicates denied audio capture permission.
    package static func isPermissionStatus(_ status: OSStatus) -> Bool {
        status == OSStatus(kAudioHardwareIllegalOperationError)
            || status == OSStatus(kAudioDevicePermissionsError)
            || status == authorizationDeniedStatus
    }

    /// Indicates whether this error is caused by or commonly associated with missing system audio capture permission.
    package var isLikelyPermissionError: Bool {
        switch self {
        case .permissionDenied, .tapCreationFailed:
            return true
        default:
            return false
        }
    }

    /// Indicates whether retrying session setup after a short delay may recover from a transient Core Audio transition.
    package var isRetryableOnReconfiguration: Bool {
        switch self {
        case .permissionDenied, .selfProcessNotFound, .processNotFound:
            return false
        case .noDefaultOutputDevice,
            .noDefaultInputDevice,
            .outputDeviceUnavailable,
            .devicePropertyUnavailable,
            .tapCreationFailed,
            .aggregateDeviceCreationFailed,
            .unsupportedAudioFormat,
            .ioProcCreationFailed,
            .ioStartFailed,
            .unexpected:
            return true
        }
    }

    /// Wraps any thrown `Error` into an `AudioCaptureError` while preserving existing `AudioCaptureError` values.
    package static func wrap(_ error: any Error) -> AudioCaptureError {
        if let captureError = error as? AudioCaptureError {
            return captureError
        }
        return .unexpected(description: error.localizedDescription)
    }

    package var errorDescription: String? {
        switch self {
        case .permissionDenied(let status):
            if let status {
                return PhaslitL10n.format(
                    "error.capture.permissionDeniedWithStatus",
                    Self.formatStatus(status)
                )
            }
            return PhaslitL10n.string("error.capture.permissionDenied")
        case .noDefaultOutputDevice:
            return PhaslitL10n.string("error.capture.noDefaultOutputDevice")
        case .noDefaultInputDevice:
            return PhaslitL10n.string("error.capture.noDefaultInputDevice")
        case .outputDeviceUnavailable(let name):
            return PhaslitL10n.format("error.capture.outputDeviceUnavailable", name)
        case .devicePropertyUnavailable(let property, let status):
            return PhaslitL10n.format(
                "error.capture.devicePropertyUnavailable",
                property,
                Self.formatStatus(status)
            )
        case .selfProcessNotFound:
            return PhaslitL10n.string("error.capture.selfProcessNotFound")
        case .processNotFound(let objectID):
            return PhaslitL10n.format("error.capture.processNotFound", UInt64(objectID))
        case .tapCreationFailed(let status):
            return PhaslitL10n.format("error.capture.tapCreationFailed", Self.formatStatus(status))
        case .aggregateDeviceCreationFailed(let status):
            return PhaslitL10n.format("error.capture.aggregateDeviceCreationFailed", Self.formatStatus(status))
        case .unsupportedAudioFormat(let description):
            return PhaslitL10n.format("error.capture.unsupportedAudioFormat", description)
        case .ioProcCreationFailed(let status):
            return PhaslitL10n.format("error.capture.ioProcCreationFailed", Self.formatStatus(status))
        case .ioStartFailed(let status):
            return PhaslitL10n.format("error.capture.ioStartFailed", Self.formatStatus(status))
        case .unexpected(let description):
            return PhaslitL10n.format("error.capture.unexpected", description)
        }
    }

    package var recoverySuggestion: String? {
        switch self {
        case .permissionDenied, .tapCreationFailed:
            return PhaslitL10n.string("error.capture.recovery.permissionDenied")
        case .noDefaultOutputDevice, .outputDeviceUnavailable:
            return PhaslitL10n.string("error.capture.recovery.outputDevice")
        case .noDefaultInputDevice:
            return PhaslitL10n.string("error.capture.recovery.inputDevice")
        case .devicePropertyUnavailable, .aggregateDeviceCreationFailed, .ioProcCreationFailed, .ioStartFailed:
            return PhaslitL10n.string("error.capture.recovery.deviceOperation")
        case .selfProcessNotFound:
            return PhaslitL10n.string("error.capture.recovery.restartApp")
        case .processNotFound:
            return PhaslitL10n.string("error.capture.recovery.processNotFound")
        case .unsupportedAudioFormat:
            return PhaslitL10n.string("error.capture.recovery.unsupportedFormat")
        case .unexpected:
            return PhaslitL10n.string("error.capture.recovery.unexpected")
        }
    }

    /// Formats an `OSStatus` code with its 4-character code when printable.
    package static func formatStatus(_ status: OSStatus) -> String {
        let value = UInt32(bitPattern: status)
        let bytes: [UInt8] = [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF),
        ]
        let isPrintable = bytes.allSatisfy { $0 >= 0x20 && $0 <= 0x7E }
        if isPrintable, let fourCC = String(bytes: bytes, encoding: .ascii) {
            return "OSStatus \(status) ('\(fourCC)')"
        }
        return "OSStatus \(status)"
    }
}
