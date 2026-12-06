import AVFoundation
import Foundation

/// Authorization state for macOS Microphone / Audio Input (`NSMicrophoneUsageDescription`).
package enum MicrophonePermissionStatus: Equatable, Sendable {
    /// The user has not yet been prompted for microphone access.
    case notDetermined
    /// Microphone / hardware audio input access has been granted.
    case authorized
    /// Microphone access was explicitly denied by the user.
    case denied
    /// Microphone access is restricted by system policy (e.g., Screen Time / MDM).
    case restricted

    /// Maps an `AVAuthorizationStatus` value from AVFoundation into `MicrophonePermissionStatus`.
    package init(authorizationStatus: AVAuthorizationStatus) {
        switch authorizationStatus {
        case .notDetermined:
            self = .notDetermined
        case .authorized:
            self = .authorized
        case .denied:
            self = .denied
        case .restricted:
            self = .restricted
        @unknown default:
            self = .denied
        }
    }

    /// Returns `true` when hardware audio input capture is authorized.
    package var isAuthorized: Bool {
        self == .authorized
    }

    /// Returns `true` when the user must grant or unblock permission in System Settings.
    package var needsSystemSettingsGuidance: Bool {
        switch self {
        case .denied, .restricted:
            return true
        case .notDetermined, .authorized:
            return false
        }
    }
}

/// Abstraction for querying and requesting macOS microphone / hardware audio input permission.
package protocol MicrophonePermissionChecking: Sendable {
    /// Returns the current microphone authorization status without triggering a system prompt.
    func checkStatus() -> MicrophonePermissionStatus

    /// Requests microphone access if not yet determined, returning the resulting authorization status.
    func requestAccess() async -> MicrophonePermissionStatus

    /// Deep link to macOS System Settings -> Privacy & Security -> Microphone.
    var systemSettingsURL: URL? { get }
}

/// Production microphone permission checker backed by `AVCaptureDevice` for `.audio` media.
///
/// Requires `NSMicrophoneUsageDescription` in `Resources/Info.plist`, and
/// `com.apple.security.device.audio-input` when building with Hardened Runtime / Notarization.
package struct AVFoundationMicrophonePermissionChecker: MicrophonePermissionChecking {
    package static let microphonePrivacySettingsURLString =
        "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"

    private let statusProvider: @Sendable () -> MicrophonePermissionStatus
    private let accessRequester: @Sendable () async -> Bool

    package init() {
        self.statusProvider = {
            MicrophonePermissionStatus(
                authorizationStatus: AVCaptureDevice.authorizationStatus(for: .audio)
            )
        }
        self.accessRequester = {
            await AVCaptureDevice.requestAccess(for: .audio)
        }
    }

    internal init(
        statusProvider: @escaping @Sendable () -> MicrophonePermissionStatus,
        accessRequester: @escaping @Sendable () async -> Bool
    ) {
        self.statusProvider = statusProvider
        self.accessRequester = accessRequester
    }

    package func checkStatus() -> MicrophonePermissionStatus {
        statusProvider()
    }

    package func requestAccess() async -> MicrophonePermissionStatus {
        let current = statusProvider()
        switch current {
        case .authorized:
            return .authorized
        case .denied, .restricted:
            return current
        case .notDetermined:
            let granted = await accessRequester()
            if granted {
                return .authorized
            }
            let updated = statusProvider()
            return updated == .notDetermined ? .denied : updated
        }
    }

    package var systemSettingsURL: URL? {
        URL(string: Self.microphonePrivacySettingsURLString)
    }
}
