import Foundation

/// Authorization state for macOS System Audio Recording (`NSAudioCaptureUsageDescription`).
public enum AudioCapturePermissionStatus: Equatable, Sendable {
    /// Permission has not yet been confirmed by an active tap session.
    case unknown
    /// System audio capture is confirmed available.
    case granted
    /// System audio capture permission is missing or denied by the user.
    case denied
}

/// Abstraction for querying system audio capture permission state and Settings deep link.
public protocol AudioCapturePermissionChecking: Sendable {
    func checkStatus() -> AudioCapturePermissionStatus
    var systemSettingsURL: URL? { get }
}

/// Non-intrusive permission helper for Core Audio Process Tap on macOS 14.2+.
///
/// Core Audio Process Tap does not expose a public preflight API distinct from Screen Recording
/// (`CGPreflightScreenCaptureAccess` returns `false` when the user grants "System Audio Recording Only").
/// To avoid false negatives and unwanted startup prompts, `checkStatus()` returns `.unknown` and
/// runtime authorization is confirmed when creating the Process Tap.
public struct CoreAudioCapturePermissionChecker: AudioCapturePermissionChecking {
    public static let systemAudioRecordingSettingsURLString =
        "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"

    public init() {}

    public func checkStatus() -> AudioCapturePermissionStatus {
        .unknown
    }

    public var systemSettingsURL: URL? {
        URL(string: Self.systemAudioRecordingSettingsURLString)
    }
}
