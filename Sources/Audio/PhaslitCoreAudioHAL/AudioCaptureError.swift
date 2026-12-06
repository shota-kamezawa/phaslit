import CoreAudio
import Foundation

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
                return "システムオーディオ録音の権限が許可されていません（\(Self.formatStatus(status))）。"
            }
            return "システムオーディオ録音の権限が許可されていません。"
        case .noDefaultOutputDevice:
            return "デフォルトのオーディオ出力デバイスが見つかりません。"
        case .noDefaultInputDevice:
            return "デフォルトのオーディオ入力デバイスが見つかりません。"
        case .outputDeviceUnavailable(let name):
            return "出力デバイス「\(name)」が利用できない状態です。"
        case .devicePropertyUnavailable(let property, let status):
            return "オーディオプロパティ（\(property)）の取得に失敗しました（\(Self.formatStatus(status))）。"
        case .selfProcessNotFound:
            return "自プロセスの AudioObjectID を特定できないため、フィードバックループ防止のためシステム全体のキャプチャを中止しました。"
        case .processNotFound(let objectID):
            return "選択されたアプリ（ObjectID: \(objectID)）が見つかりません。一覧を更新して再度お試しください。"
        case .tapCreationFailed(let status):
            return "Process Tap の作成に失敗しました（\(Self.formatStatus(status))）。"
        case .aggregateDeviceCreationFailed(let status):
            return "Aggregate Device の作成に失敗しました（\(Self.formatStatus(status))）。"
        case .unsupportedAudioFormat(let description):
            return "未対応のオーディオフォーマットです（\(description)）。"
        case .ioProcCreationFailed(let status):
            return "オーディオ IO コールバックの登録に失敗しました（\(Self.formatStatus(status))）。"
        case .ioStartFailed(let status):
            return "オーディオ出力の開始に失敗しました（\(Self.formatStatus(status))）。"
        case .unexpected(let description):
            return "オーディオ処理で予期しないエラーが発生しました（\(description)）。"
        }
    }

    package var recoverySuggestion: String? {
        switch self {
        case .permissionDenied, .tapCreationFailed:
            return "システム設定の「プライバシーとセキュリティ」＞「画面収録とシステムオーディオ録音」で Phaslit を許可し、再試行してください。"
        case .noDefaultOutputDevice, .outputDeviceUnavailable:
            return "ヘッドホンやスピーカーなどの出力デバイスが接続されているか確認し、再度開始してください。"
        case .noDefaultInputDevice:
            return "オーディオインターフェースやマイクなどの入力デバイスが接続されているか確認し、再度お試しください。"
        case .devicePropertyUnavailable, .aggregateDeviceCreationFailed, .ioProcCreationFailed, .ioStartFailed:
            return "出力デバイスの接続状態を確認のうえ、もう一度開始をお試しください。"
        case .selfProcessNotFound:
            return "アプリを再起動してからもう一度お試しください。"
        case .processNotFound:
            return "対象アプリが起動しているか確認し、一覧を更新して選択し直してください。"
        case .unsupportedAudioFormat:
            return "Audio MIDI 設定で出力デバイスのフォーマット（32-bit Float PCM 対応）を確認してください。"
        case .unexpected:
            return "問題が続く場合はアプリを再起動してお試しください。"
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
