import PhaslitLocalization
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
                    Text(PhaslitL10n.string("permission.audio.title"))
                        .font(DesignTokens.Typography.sectionHeader)
                    Text(PhaslitL10n.string("permission.audio.description"))
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(PhaslitL10n.string("permission.audio.step1"))
                Text(PhaslitL10n.string("permission.audio.step2"))
                Text(PhaslitL10n.string("permission.audio.step3"))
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
                    Label(PhaslitL10n.string("permission.openSystemSettings"), systemImage: "gearshape")
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Status.warning)
                .controlSize(.small)
                .accessibilityLabel(PhaslitL10n.string("permission.audio.openSettings.accessibility"))

                Button {
                    onRetry()
                } label: {
                    Label(PhaslitL10n.string("common.retry"), systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(PhaslitL10n.string("permission.audio.retry.accessibility"))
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
