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
    struct AuthorizationStatusCase: Sendable, CustomTestStringConvertible {
        let label: String
        let avStatus: AVAuthorizationStatus
        let expected: MicrophonePermissionStatus
        let isAuthorized: Bool
        let needsSystemSettingsGuidance: Bool

        var testDescription: String { label }
    }

    @Test(
        "Maps AVAuthorizationStatus values to MicrophonePermissionStatus accurately",
        arguments: [
            AuthorizationStatusCase(
                label: "notDetermined",
                avStatus: .notDetermined,
                expected: .notDetermined,
                isAuthorized: false,
                needsSystemSettingsGuidance: false
            ),
            AuthorizationStatusCase(
                label: "authorized",
                avStatus: .authorized,
                expected: .authorized,
                isAuthorized: true,
                needsSystemSettingsGuidance: false
            ),
            AuthorizationStatusCase(
                label: "denied",
                avStatus: .denied,
                expected: .denied,
                isAuthorized: false,
                needsSystemSettingsGuidance: true
            ),
            AuthorizationStatusCase(
                label: "restricted",
                avStatus: .restricted,
                expected: .restricted,
                isAuthorized: false,
                needsSystemSettingsGuidance: true
            ),
        ]
    )
    func mapsAuthorizationStatuses(testCase: AuthorizationStatusCase) {
        // When
        let actual = MicrophonePermissionStatus(authorizationStatus: testCase.avStatus)

        // Then
        #expect(actual == testCase.expected)
        #expect(actual.isAuthorized == testCase.isAuthorized)
        #expect(actual.needsSystemSettingsGuidance == testCase.needsSystemSettingsGuidance)
    }

    @Test("Exposes macOS Microphone privacy settings deep link")
    func systemSettingsURLPointsToMicrophonePrivacy() {
        let checker = AVFoundationMicrophonePermissionChecker()
        #expect(
            checker.systemSettingsURL?.absoluteString
                == "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        )
    }

    @Test(
        "Returns existing authorized/denied/restricted status without invoking access prompt",
        arguments: [MicrophonePermissionStatus.authorized, .denied, .restricted]
    )
    func skipsPromptWhenStatusIsAlreadyDetermined(initialStatus: MicrophonePermissionStatus) async {
        // Given
        let box = MutableStatusBox(initialStatus)
        let checker = AVFoundationMicrophonePermissionChecker(
            statusProvider: { box.current() },
            accessRequester: {
                box.recordRequest()
                return true
            }
        )

        // When
        let checked = checker.checkStatus()
        let result = await checker.requestAccess()

        // Then
        #expect(checked == initialStatus)
        #expect(result == initialStatus)
        #expect(box.requestCount == 0)
    }

    struct NotDeterminedPromptCase: Sendable, CustomTestStringConvertible {
        let label: String
        let granted: Bool
        let postPromptStatus: MicrophonePermissionStatus?
        let expectedResult: MicrophonePermissionStatus

        var testDescription: String { label }
    }

    @Test(
        "Prompts when status is notDetermined and resolves granted, denied, or restricted outcomes",
        arguments: [
            NotDeterminedPromptCase(
                label: "user grants access -> authorized",
                granted: true,
                postPromptStatus: .authorized,
                expectedResult: .authorized
            ),
            NotDeterminedPromptCase(
                label: "user declines access -> denied",
                granted: false,
                postPromptStatus: nil,
                expectedResult: .denied
            ),
            NotDeterminedPromptCase(
                label: "system policy restricts during request -> restricted",
                granted: false,
                postPromptStatus: .restricted,
                expectedResult: .restricted
            ),
        ]
    )
    func requestsAccessWhenNotDetermined(testCase: NotDeterminedPromptCase) async {
        // Given
        let box = MutableStatusBox(.notDetermined)
        let checker = AVFoundationMicrophonePermissionChecker(
            statusProvider: { box.current() },
            accessRequester: {
                box.recordRequest()
                if let nextStatus = testCase.postPromptStatus {
                    box.set(nextStatus)
                }
                return testCase.granted
            }
        )

        // When
        let initialStatus = checker.checkStatus()
        let result = await checker.requestAccess()

        // Then
        #expect(initialStatus == .notDetermined)
        #expect(result == testCase.expectedResult)
        #expect(box.requestCount == 1)
    }
}
