import AVFoundation
import Foundation
import PhaslitCoreAudioHAL
import Testing

@testable import PhaslitInputMonitor

private final class MutableStatusBox: @unchecked Sendable {
    private let lock = NSLock()
    private var status: MicrophonePermissionStatus
    private(set) var requestCount = 0

    init(_ status: MicrophonePermissionStatus) {
        self.status = status
    }

    func current() -> MicrophonePermissionStatus {
        lock.lock()
        defer { lock.unlock() }
        return status
    }

    func set(_ newStatus: MicrophonePermissionStatus) {
        lock.lock()
        defer { lock.unlock() }
        status = newStatus
    }

    func recordRequest() {
        lock.lock()
        defer { lock.unlock() }
        requestCount += 1
    }
}

@Suite("MicrophonePermission Tests")
struct MicrophonePermissionTests {
    @Test("Maps AVAuthorizationStatus values to MicrophonePermissionStatus accurately")
    func mapsAuthorizationStatuses() {
        let notDetermined = MicrophonePermissionStatus(authorizationStatus: .notDetermined)
        #expect(notDetermined == .notDetermined)
        #expect(!notDetermined.isAuthorized)
        #expect(!notDetermined.needsSystemSettingsGuidance)

        let authorized = MicrophonePermissionStatus(authorizationStatus: .authorized)
        #expect(authorized == .authorized)
        #expect(authorized.isAuthorized)
        #expect(!authorized.needsSystemSettingsGuidance)

        let denied = MicrophonePermissionStatus(authorizationStatus: .denied)
        #expect(denied == .denied)
        #expect(!denied.isAuthorized)
        #expect(denied.needsSystemSettingsGuidance)

        let restricted = MicrophonePermissionStatus(authorizationStatus: .restricted)
        #expect(restricted == .restricted)
        #expect(!restricted.isAuthorized)
        #expect(restricted.needsSystemSettingsGuidance)
    }

    @Test("Exposes macOS Microphone privacy settings deep link")
    func systemSettingsURLPointsToMicrophonePrivacy() {
        let checker = AVFoundationMicrophonePermissionChecker()
        #expect(
            checker.systemSettingsURL?.absoluteString
                == "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        )
    }

    @Test("Returns existing authorized/denied/restricted status without invoking access prompt")
    func skipsPromptWhenStatusIsAlreadyDetermined() async {
        for initialStatus: MicrophonePermissionStatus in [.authorized, .denied, .restricted] {
            let box = MutableStatusBox(initialStatus)
            let checker = AVFoundationMicrophonePermissionChecker(
                statusProvider: { box.current() },
                accessRequester: {
                    box.recordRequest()
                    return true
                }
            )

            #expect(checker.checkStatus() == initialStatus)
            let result = await checker.requestAccess()
            #expect(result == initialStatus)
            #expect(box.requestCount == 0)
        }
    }

    @Test("Prompts when status is notDetermined and returns authorized when user grants access")
    func requestsAccessWhenNotDeterminedAndGranted() async {
        let box = MutableStatusBox(.notDetermined)
        let checker = AVFoundationMicrophonePermissionChecker(
            statusProvider: { box.current() },
            accessRequester: {
                box.recordRequest()
                box.set(.authorized)
                return true
            }
        )

        #expect(checker.checkStatus() == .notDetermined)
        let result = await checker.requestAccess()
        #expect(result == .authorized)
        #expect(box.requestCount == 1)
    }

    @Test("Prompts when status is notDetermined and falls back to denied when user declines access")
    func requestsAccessWhenNotDeterminedAndDenied() async {
        let box = MutableStatusBox(.notDetermined)
        let checker = AVFoundationMicrophonePermissionChecker(
            statusProvider: { box.current() },
            accessRequester: {
                box.recordRequest()
                return false
            }
        )

        let result = await checker.requestAccess()
        #expect(result == .denied)
        #expect(box.requestCount == 1)
    }

    @Test("Preserves restricted status if system policy restricts access during request")
    func preservesRestrictedAfterDeclinedRequest() async {
        let box = MutableStatusBox(.notDetermined)
        let checker = AVFoundationMicrophonePermissionChecker(
            statusProvider: { box.current() },
            accessRequester: {
                box.recordRequest()
                box.set(.restricted)
                return false
            }
        )

        let result = await checker.requestAccess()
        #expect(result == .restricted)
        #expect(box.requestCount == 1)
    }
}
