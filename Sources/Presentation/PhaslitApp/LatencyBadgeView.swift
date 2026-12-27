import Observation
import PhaslitApplication
import SwiftUI

/// Compact latency badge showing headline latency (e.g. `+66 ms`, `出力遅延 44 ms`, or `9.4 ms`)
/// with both hover tooltip (`.help`) and click popover breakdown details.
struct LatencyBadgeView: View {
    let presentation: LatencyBadgePresentation
    @Bindable var uiState: LatencyBadgeUIState
    var fixedWidth: CGFloat? = nil
    var fixedHeight: CGFloat? = nil

    var body: some View {
        Button {
            uiState.isBreakdownPresented.toggle()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "clock")
                    .font(.caption2)
                Text(presentation.compactText)
                    .font(.caption.monospacedDigit().weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, DesignTokens.Spacing.xs)
            .padding(.vertical, 2)
            .frame(width: fixedWidth, height: fixedHeight, alignment: .center)
            .background(.quaternary.opacity(0.6), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(presentation.tooltipText)
        .popover(isPresented: $uiState.isBreakdownPresented, arrowEdge: .bottom) {
            breakdownPopoverContent
        }
    }

    private var breakdownPopoverContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(presentation.popoverTitle)
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 12)
                Text(presentation.headlineValue)
                    .font(.subheadline.monospacedDigit().weight(.semibold))
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                ForEach(presentation.primaryRows) { row in
                    breakdownRow(
                        label: row.label,
                        value: row.value,
                        isSecondary: row.isSecondary
                    )
                }
            }

            if let secondaryRow = presentation.secondaryRow {
                Divider()

                breakdownRow(
                    label: secondaryRow.label,
                    value: secondaryRow.value,
                    isSecondary: secondaryRow.isSecondary
                )
            }

            if let footnote = presentation.footnote {
                Text(footnote)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(width: presentation.popoverWidth)
    }

    private func breakdownRow(label: String, value: String, isSecondary: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(isSecondary ? .secondary : .primary)
            Spacer(minLength: 8)
            Text(value)
                .font(.caption.monospacedDigit())
                .foregroundStyle(isSecondary ? .secondary : .primary)
        }
    }
}
