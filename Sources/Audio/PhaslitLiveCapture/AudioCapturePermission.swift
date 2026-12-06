import Foundation

/// Authorization state for macOS System Audio Recording (`NSAudioCaptureUsageDescription`).
package enum AudioCapturePermissionStatus: Equatable, Sendable {
    /// Permission has not yet been confirmed by an active tap session.
    case unknown
    /// System audio capture is confirmed available.
    case granted
    /// System audio capture permission is missing or denied by the user.
    case denied
}

/// Abstraction for querying system audio capture permission state and Settings deep link.
package protocol AudioCapturePermissionChecking: Sendable {
    func checkStatus() -> AudioCapturePermissionStatus
    var systemSettingsURL: URL? { get }
}

/// Non-intrusive permission helper for Core Audio Process Tap on macOS 14.2+.
///
/// Core Audio Process Tap does not expose a public preflight API distinct from Screen Recording
/// (`CGPreflightScreenCaptureAccess` returns `false` when the user grants "System Audio Recording Only").
/// To avoid false negatives and unwanted startup prompts, `checkStatus()` returns `.unknown` and
/// runtime authorization is confirmed when creating the Process Tap.
package struct CoreAudioCapturePermissionChecker: AudioCapturePermissionChecking {
    package static let systemAudioRecordingSettingsURLString =
        "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"

    package init() {}

    package func checkStatus() -> AudioCapturePermissionStatus {
        .unknown
    }

    package var systemSettingsURL: URL? {
        URL(string: Self.systemAudioRecordingSettingsURLString)
    }
}
