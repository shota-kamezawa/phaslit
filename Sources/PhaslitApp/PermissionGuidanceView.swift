import SwiftUI

/// Guided recovery card shown when macOS System Audio Recording permission is missing or denied.
struct PermissionGuidanceView: View {
    let detailMessage: String?
    let onOpenSettings: () -> Void
    let onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(.orange)
                    .font(.subheadline)
                VStack(alignment: .leading, spacing: 3) {
                    Text("システムオーディオ録音権限が必要です")
                        .font(.subheadline.weight(.semibold))
                    Text("macOS で音声をキャプチャするには、プライバシー設定で Phaslit を許可する必要があります。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("1. 「システム設定を開く」をクリック")
                Text("2. 「プライバシーとセキュリティ」＞「画面収録とシステムオーディオ録音」を開く")
                Text("3. 「Phaslit」をオンにして「再試行」（反映されない場合はアプリを再起動）")
            }
            .font(.caption)
            .foregroundStyle(.primary)
            .padding(.leading, 22)

            if let detailMessage, !detailMessage.isEmpty {
                Text(detailMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(.leading, 22)
            }

            HStack(spacing: 8) {
                Button {
                    onOpenSettings()
                } label: {
                    Label("システム設定を開く", systemImage: "gearshape")
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)

                Button {
                    onRetry()
                } label: {
                    Label("再試行", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.leading, 22)
            .padding(.top, 2)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
        )
    }
}
