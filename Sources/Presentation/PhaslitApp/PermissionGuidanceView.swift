import SwiftUI

/// Guided recovery card shown inside the live source dock slot when macOS System Audio Recording
/// permission is missing or denied.
struct PermissionGuidanceView: View {
    let detailMessage: String?
    let onOpenSettings: () -> Void
    let onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(DesignTokens.Status.warning)
                    .font(.subheadline)
                VStack(alignment: .leading, spacing: 2) {
                    Text("システムオーディオ録音権限が必要です")
                        .font(DesignTokens.Typography.sectionHeader)
                    Text("macOS で音声をキャプチャするには、プライバシー設定で Phaslit を許可してください。")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("1. 「システム設定を開く」をクリック")
                Text("2. 「プライバシーとセキュリティ」＞「画面収録とシステムオーディオ録音」を開く")
                Text("3. 「Phaslit」をオンにして「再試行」（反映されない場合はアプリを再起動）")
            }
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(.primary)
            .padding(.leading, 22)

            if let detailMessage, !detailMessage.isEmpty {
                Text(detailMessage)
                    .font(DesignTokens.Typography.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
                    .padding(.leading, 22)
            }

            Spacer(minLength: 0)

            HStack(spacing: DesignTokens.Spacing.sm) {
                Button {
                    onOpenSettings()
                } label: {
                    Label("システム設定を開く", systemImage: "gearshape")
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Status.warning)
                .controlSize(.small)
                .accessibilityLabel("システム設定のシステムオーディオ録音権限を開く")

                Button {
                    onRetry()
                } label: {
                    Label("再試行", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel("システムオーディオ録音権限を再試行")
            }
            .padding(.leading, 22)
        }
        .padding(DesignTokens.Spacing.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            DesignTokens.Status.warning.opacity(0.11),
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
                .strokeBorder(DesignTokens.Status.warning.opacity(0.35), lineWidth: DesignTokens.Radius.borderWidth)
        )
        .reportMainWindowLayoutFrame("livePermissionGuidance")
    }
}
