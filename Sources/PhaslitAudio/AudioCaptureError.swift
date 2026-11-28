import CoreAudio
import Foundation

/// Errors that can occur during Core Audio Process Tap capture and passthrough.
public enum AudioCaptureError: Error, LocalizedError, Sendable, Equatable {
    case noDefaultOutputDevice
    case devicePropertyUnavailable(property: String, status: OSStatus)
    case selfProcessNotFound
    case processNotFound(AudioObjectID)
    case tapCreationFailed(status: OSStatus)
    case aggregateDeviceCreationFailed(status: OSStatus)
    case unsupportedAudioFormat(description: String)
    case ioProcCreationFailed(status: OSStatus)
    case ioStartFailed(status: OSStatus)

    public var errorDescription: String? {
        switch self {
        case .noDefaultOutputDevice:
            return "デフォルトのオーディオ出力デバイスが見つかりません。"
        case .devicePropertyUnavailable(let property, let status):
            return "オーディオプロパティ（\(property)）の取得に失敗しました（\(Self.formatStatus(status))）。"
        case .selfProcessNotFound:
            return "自プロセスの AudioObjectID を特定できないため、フィードバックループ防止のためシステム全体のキャプチャを中止しました。"
        case .processNotFound(let objectID):
            return "選択されたアプリ（ObjectID: \(objectID)）が見つかりません。一覧を更新して再度お試しください。"
        case .tapCreationFailed(let status):
            return "Process Tap の作成に失敗しました（\(Self.formatStatus(status))）。"
                + "システム設定の「プライバシーとセキュリティ」＞「画面収録とシステムオーディオ録音」で "
                + "Phaslit が許可されているか確認してください。"
        case .aggregateDeviceCreationFailed(let status):
            return "Aggregate Device の作成に失敗しました（\(Self.formatStatus(status))）。"
        case .unsupportedAudioFormat(let description):
            return "未対応のオーディオフォーマットです（\(description)）。"
        case .ioProcCreationFailed(let status):
            return "オーディオ IO コールバックの登録に失敗しました（\(Self.formatStatus(status))）。"
        case .ioStartFailed(let status):
            return "オーディオ出力の開始に失敗しました（\(Self.formatStatus(status))）。"
        }
    }

    /// Formats an `OSStatus` code with its 4-character code when printable.
    public static func formatStatus(_ status: OSStatus) -> String {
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
