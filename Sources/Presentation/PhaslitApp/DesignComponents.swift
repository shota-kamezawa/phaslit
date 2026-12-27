import PhaslitApplication
import SwiftUI

// MARK: - SurfaceCard

/// Unified card container providing consistent background fill, corner radius, 1 pt border, and inner padding.
struct SurfaceCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme

    let padding: EdgeInsets
    let alignment: Alignment
    let content: Content

    init(
        padding: EdgeInsets = EdgeInsets(
            top: DesignTokens.Spacing.md,
            leading: DesignTokens.Spacing.md,
            bottom: DesignTokens.Spacing.md,
            trailing: DesignTokens.Spacing.md
        ),
        alignment: Alignment = .topLeading,
        @ViewBuilder content: () -> Content
    ) {
        self.padding = padding
        self.alignment = alignment
        self.content = content()
    }

    init(
        horizontalPadding: CGFloat = DesignTokens.Spacing.md,
        verticalPadding: CGFloat = DesignTokens.Spacing.md,
        alignment: Alignment = .topLeading,
        @ViewBuilder content: () -> Content
    ) {
        self.init(
            padding: EdgeInsets(
                top: verticalPadding,
                leading: horizontalPadding,
                bottom: verticalPadding,
                trailing: horizontalPadding
            ),
            alignment: alignment,
            content: content
        )
    }

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: alignment)
            .background(
                DesignTokens.Surface.card(for: colorScheme),
                in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
            )
            .overlay {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
                    .strokeBorder(
                        DesignTokens.Surface.borderSubtle(for: colorScheme),
                        lineWidth: DesignTokens.Radius.borderWidth
                    )
            }
    }
}

// MARK: - SectionHeader

/// Fixed-height card header row combining title, optional secondary subtitle, and a trailing action slot.
struct SectionHeader<Trailing: View>: View {
    let title: String
    let subtitle: String?
    let trailing: Trailing

    init(
        _ title: String,
        subtitle: String? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
            HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.xs) {
                Text(title)
                    .font(DesignTokens.Typography.sectionHeader)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(DesignTokens.Typography.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: DesignTokens.Spacing.xxs)
            trailing
        }
        .frame(minHeight: 22)
    }
}

extension SectionHeader where Trailing == EmptyView {
    init(_ title: String, subtitle: String? = nil) {
        self.init(title, subtitle: subtitle) {
            EmptyView()
        }
    }
}

// MARK: - ParameterSliderRow

/// Standardized DSP/control slider row with monospaced numeric readout and an optional
/// always-allocated reset button that disables rather than disappearing at default values.
struct ParameterSliderRow<Value: BinaryFloatingPoint>: View where Value.Stride: BinaryFloatingPoint {
    let label: String
    @Binding var value: Value
    let range: ClosedRange<Value>
    let step: Value.Stride?
    let formattedValue: String
    let valueMinWidth: CGFloat
    let isDefault: Bool
    let resetTitle: String?
    let resetHelp: String?
    let onReset: (() -> Void)?
    let accessibilityLabel: String

    init(
        label: String,
        value: Binding<Value>,
        in range: ClosedRange<Value>,
        step: Value.Stride? = nil,
        formattedValue: String,
        valueMinWidth: CGFloat = DesignTokens.Typography.NumericMinWidth.pan,
        isDefault: Bool = true,
        resetTitle: String? = nil,
        resetHelp: String? = nil,
        onReset: (() -> Void)? = nil,
        accessibilityLabel: String? = nil
    ) {
        self.label = label
        self._value = value
        self.range = range
        self.step = step
        self.formattedValue = formattedValue
        self.valueMinWidth = valueMinWidth
        self.isDefault = isDefault
        self.resetTitle = resetTitle
        self.resetHelp = resetHelp
        self.onReset = onReset
        self.accessibilityLabel = accessibilityLabel ?? label
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Text(label)
                    .font(DesignTokens.Typography.parameterLabel)
                    .lineLimit(1)
                Spacer(minLength: DesignTokens.Spacing.xxs)
                Text(formattedValue)
                    .font(DesignTokens.Typography.numericCaption)
                    .foregroundStyle(isDefault ? .secondary : .primary)
                    .frame(minWidth: valueMinWidth, alignment: .trailing)

                if let resetTitle, let onReset {
                    Button(resetTitle) {
                        onReset()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isDefault)
                    .help(resetHelp ?? "\(label) を初期値にリセット")
                    .accessibilityLabel(resetHelp ?? "\(label) を初期値にリセット")
                }
            }

            sliderControl
                .controlSize(.small)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityValue(formattedValue)
        }
    }

    @ViewBuilder
    private var sliderControl: some View {
        if let step, step > 0 {
            Slider(value: $value, in: range, step: step)
        } else {
            Slider(value: $value, in: range)
        }
    }
}

// MARK: - StatusBadge

/// Fixed-width operational status badge pairing color, icon/shape, and unified text label
/// so header layout never shifts when status text changes.
struct StatusBadge: View {
    @Environment(\.colorScheme) private var colorScheme

    let status: OperationalStatus
    let fixedWidth: CGFloat

    init(
        status: OperationalStatus,
        fixedWidth: CGFloat = DesignTokens.Layout.statusBadgeWidth
    ) {
        self.status = status
        self.fixedWidth = fixedWidth
    }

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            statusIndicator
                .frame(width: 12, height: 12, alignment: .center)
            Text(status.label)
                .font(.caption.weight(.medium))
                .foregroundStyle(status == .stopped ? .secondary : .primary)
                .lineLimit(1)
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .frame(width: fixedWidth, height: 24, alignment: .center)
        .background(
            DesignTokens.Status.badgeBackground(for: status, colorScheme: colorScheme),
            in: Capsule()
        )
        .overlay {
            Capsule()
                .strokeBorder(
                    DesignTokens.Status.tint(for: status).opacity(status == .stopped ? 0.25 : 0.45),
                    lineWidth: DesignTokens.Radius.borderWidth
                )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("ステータス")
        .accessibilityValue(status.label)
    }

    @ViewBuilder
    private var statusIndicator: some View {
        let tint = DesignTokens.Status.tint(for: status)
        if status == .reconfiguring {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.7)
        } else {
            Image(systemName: DesignTokens.Status.symbolName(for: status))
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(tint)
        }
    }
}

// MARK: - FloatingNoticeOverlay

/// Observable UI state controlling the error detail popover in `FloatingNoticeOverlay`,
/// matching the repository's `@Observable` UI state pattern for deterministic testing.
@MainActor
@Observable
final class FloatingNoticeOverlayUIState {
    var isErrorDetailPresented: Bool

    init(isErrorDetailPresented: Bool = false) {
        self.isErrorDetailPresented = isErrorDetailPresented
    }
}

/// Non-displacing bottom-right overlay stacking up to one transient status notice above
/// one persistent error notice with a popover for full error details and recovery text.
struct FloatingNoticeOverlay: View {
    @Environment(\.colorScheme) private var colorScheme

    let statusNotice: String?
    let errorMessage: String?
    let errorRecoverySuggestion: String?
    let maxWidth: CGFloat
    let isErrorDetailPresented: Binding<Bool>
    let onDismissNotice: () -> Void
    let onDismissError: () -> Void
    let onNoticeHoverChanged: ((Bool) -> Void)?

    init(
        statusNotice: String? = nil,
        errorMessage: String? = nil,
        errorRecoverySuggestion: String? = nil,
        maxWidth: CGFloat = DesignTokens.Layout.overlayMaxWidth,
        isErrorDetailPresented: Binding<Bool> = .constant(false),
        onDismissNotice: @escaping () -> Void = {},
        onDismissError: @escaping () -> Void = {},
        onNoticeHoverChanged: ((Bool) -> Void)? = nil
    ) {
        self.statusNotice = statusNotice
        self.errorMessage = errorMessage
        self.errorRecoverySuggestion = errorRecoverySuggestion
        self.maxWidth = maxWidth
        self.isErrorDetailPresented = isErrorDetailPresented
        self.onDismissNotice = onDismissNotice
        self.onDismissError = onDismissError
        self.onNoticeHoverChanged = onNoticeHoverChanged
    }

    init(
        statusNotice: String? = nil,
        errorMessage: String? = nil,
        errorRecoverySuggestion: String? = nil,
        maxWidth: CGFloat = DesignTokens.Layout.overlayMaxWidth,
        uiState: FloatingNoticeOverlayUIState,
        onDismissNotice: @escaping () -> Void = {},
        onDismissError: @escaping () -> Void = {},
        onNoticeHoverChanged: ((Bool) -> Void)? = nil
    ) {
        self.init(
            statusNotice: statusNotice,
            errorMessage: errorMessage,
            errorRecoverySuggestion: errorRecoverySuggestion,
            maxWidth: maxWidth,
            isErrorDetailPresented: Binding(
                get: { uiState.isErrorDetailPresented },
                set: { uiState.isErrorDetailPresented = $0 }
            ),
            onDismissNotice: onDismissNotice,
            onDismissError: onDismissError,
            onNoticeHoverChanged: onNoticeHoverChanged
        )
    }

    /// Indicates whether at least one overlay item is currently visible.
    var hasVisibleItem: Bool {
        normalizedStatusNotice != nil || normalizedErrorMessage != nil
    }

    private var normalizedStatusNotice: String? {
        guard let statusNotice, !statusNotice.isEmpty else {
            return nil
        }
        return statusNotice
    }

    private var normalizedErrorMessage: String? {
        guard let errorMessage, !errorMessage.isEmpty else {
            return nil
        }
        return errorMessage
    }

    var body: some View {
        if hasVisibleItem {
            VStack(alignment: .trailing, spacing: DesignTokens.Layout.overlayStackSpacing) {
                if let notice = normalizedStatusNotice {
                    statusNoticeToast(message: notice)
                }
                if let error = normalizedErrorMessage {
                    errorToast(message: error, recoverySuggestion: errorRecoverySuggestion)
                }
            }
            .frame(maxWidth: maxWidth, alignment: .trailing)
        }
    }

    private func statusNoticeToast(message: String) -> some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(DesignTokens.Status.notice)
                .font(.subheadline)
            Text(message)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.primary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: DesignTokens.Spacing.xxs)
            Button {
                onDismissNotice()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("閉じる")
            .accessibilityLabel("ステータス通知を閉じる")
        }
        .padding(DesignTokens.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            DesignTokens.Surface.elevatedMaterial,
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.overlay)
        )
        .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.Radius.overlay)
                .strokeBorder(
                    DesignTokens.Status.notice.opacity(colorScheme == .dark ? 0.55 : 0.4),
                    lineWidth: DesignTokens.Radius.borderWidth
                )
        }
        .onHover { isHovering in
            onNoticeHoverChanged?(isHovering)
        }
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 8, y: 3)
    }

    private func errorToast(message: String, recoverySuggestion: String?) -> some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(DesignTokens.Status.error)
                .font(.subheadline)
            Text(message)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: DesignTokens.Spacing.xxs)
            Button("詳細") {
                isErrorDetailPresented.wrappedValue.toggle()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .accessibilityLabel("エラーの詳細を表示")
            .popover(isPresented: isErrorDetailPresented, arrowEdge: .top) {
                errorDetailPopover(message: message, recoverySuggestion: recoverySuggestion)
            }
            Button {
                isErrorDetailPresented.wrappedValue = false
                onDismissError()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("閉じる")
            .accessibilityLabel("エラー通知を閉じる")
        }
        .padding(DesignTokens.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            DesignTokens.Surface.elevatedMaterial,
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.overlay)
        )
        .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.Radius.overlay)
                .strokeBorder(
                    DesignTokens.Status.error.opacity(colorScheme == .dark ? 0.65 : 0.45),
                    lineWidth: DesignTokens.Radius.borderWidth
                )
        }
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.4 : 0.14), radius: 10, y: 4)
    }

    private func errorDetailPopover(message: String, recoverySuggestion: String?) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            Label("エラー詳細", systemImage: "exclamationmark.triangle.fill")
                .font(DesignTokens.Typography.sectionHeader)
                .foregroundStyle(DesignTokens.Status.error)
            Text(message)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let recoverySuggestion, !recoverySuggestion.isEmpty {
                Divider()
                Text(recoverySuggestion)
                    .font(DesignTokens.Typography.caption2)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(DesignTokens.Spacing.md)
        .frame(width: 320, alignment: .leading)
    }
}

// MARK: - SwiftUI Previews (Command Line Tools Compatible)

struct DesignComponents_Previews: PreviewProvider {
    static var previews: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                StatusBadge(status: .stopped)
                StatusBadge(status: .active)
                StatusBadge(status: .bypassed)
                StatusBadge(status: .reconfiguring)
                StatusBadge(status: .paused)
            }

            SurfaceCard {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    SectionHeader("空間 DSP", subtitle: "24 dB/oct") {
                        Button("リセット") {}
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                    ParameterSliderRow(
                        label: "Pan",
                        value: .constant(-0.35),
                        in: -1.0...1.0,
                        formattedValue: "L35",
                        valueMinWidth: DesignTokens.Typography.NumericMinWidth.pan,
                        isDefault: false,
                        resetTitle: "中央",
                        onReset: {}
                    )
                    ParameterSliderRow(
                        label: "Gain",
                        value: .constant(3.5),
                        in: 0.0...12.0,
                        formattedValue: "+3.5 dB",
                        valueMinWidth: DesignTokens.Typography.NumericMinWidth.gain,
                        isDefault: false,
                        resetTitle: "0 dB",
                        onReset: {}
                    )
                }
            }

            FloatingNoticeOverlay(
                statusNotice: "出力先を「Studio Headphones」へ切り替えました。",
                errorMessage: "オーディオデバイスの再初期化に失敗しました。",
                errorRecoverySuggestion: "出力デバイスの接続を確認してから再試行してください。"
            )
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(width: 600)
    }
}
