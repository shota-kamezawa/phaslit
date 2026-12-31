import CoreGraphics
import Observation
import PhaslitLocalization
import SwiftUI

/// Non-persisted tab selection for the trailing inspector pane in the main window.
enum MainInspectorTab: String, CaseIterable, Hashable, Sendable {
    case spatialDSP
    case inputMonitor

    var label: String {
        switch self {
        case .spatialDSP:
            return PhaslitL10n.string("inspector.tab.spatialDSP")
        case .inputMonitor:
            return PhaslitL10n.string("inputMonitor.title")
        }
    }
}

/// Observable non-persisted UI state for the main Phaslit window.
@MainActor
@Observable
final class MainWindowUIState {
    var selectedInspectorTab: MainInspectorTab
    let noticeOverlayState: FloatingNoticeOverlayUIState

    init(
        selectedInspectorTab: MainInspectorTab = .spatialDSP,
        noticeOverlayState: FloatingNoticeOverlayUIState = FloatingNoticeOverlayUIState()
    ) {
        self.selectedInspectorTab = selectedInspectorTab
        self.noticeOverlayState = noticeOverlayState
    }
}

/// Shared sizing, breakpoint, and column-proportion constants for the main Phaslit window,
/// aligned 1:1 with `DesignTokens.Layout` (`docs/design.md` Section 3.1).
enum MainWindowLayoutMetrics {
    /// Default content size tuned to fit comfortably on 13–14 inch laptop displays without scrolling.
    static let defaultWidth: CGFloat = DesignTokens.Layout.defaultWidth
    static let defaultHeight: CGFloat = DesignTokens.Layout.defaultHeight

    /// Minimum resizable window content size; below `twoColumnBreakpoint` the body stacks into one column.
    static let minWidth: CGFloat = DesignTokens.Layout.minWidth
    static let minHeight: CGFloat = DesignTokens.Layout.minHeight

    /// Window width threshold at or above which the main area uses the two-column layout.
    static let twoColumnBreakpoint: CGFloat = DesignTokens.Layout.twoColumnBreakpoint

    static let contentHorizontalPadding: CGFloat = DesignTokens.Layout.contentHorizontalPadding
    static let contentVerticalPadding: CGFloat = DesignTokens.Layout.contentVerticalPadding
    static let columnSpacing: CGFloat = DesignTokens.Layout.columnSpacing
    static let stackSpacing: CGFloat = DesignTokens.Layout.sectionSpacing
    static let leadingColumnWidthRatio: CGFloat = DesignTokens.Layout.leadingColumnWidthRatio

    static let spectrumMapMinHeight: CGFloat = DesignTokens.Layout.spectrumPlotMinHeight
    static let spectrumMapCompactHeight: CGFloat = DesignTokens.Layout.spectrumPlotMinHeight

    /// Inner content-width threshold corresponding to `twoColumnBreakpoint` after horizontal padding.
    static var twoColumnContentBreakpoint: CGFloat {
        twoColumnBreakpoint - contentHorizontalPadding * 2
    }

    /// Returns whether the two-column layout should be active for the given inner content width.
    static func isTwoColumn(contentWidth: CGFloat, breakpoint: CGFloat = twoColumnContentBreakpoint) -> Bool {
        contentWidth.isFinite && contentWidth >= breakpoint
    }

    /// Computes leading and trailing column widths for two-column mode.
    static func columnWidths(
        contentWidth: CGFloat,
        spacing: CGFloat = columnSpacing,
        leadingWidthRatio: CGFloat = leadingColumnWidthRatio
    ) -> (leading: CGFloat, trailing: CGFloat) {
        let safeWidth = contentWidth.isFinite ? max(2, contentWidth) : defaultWidth - contentHorizontalPadding * 2
        let safeSpacing = spacing.isFinite ? max(0, spacing) : 0
        let usableWidth = max(2, safeWidth - safeSpacing)
        let clampedRatio = leadingWidthRatio.isFinite ? min(max(leadingWidthRatio, 0.25), 0.75) : 0.5
        let leading = (usableWidth * clampedRatio).rounded(.down)
        let trailing = max(1, usableWidth - leading)
        return (leading: leading, trailing: trailing)
    }
}

/// Responsive two-column SwiftUI `Layout` that preserves subview structural identity across width changes.
///
/// When the proposed width meets or exceeds `breakpoint`, the first two subviews are placed side by side
/// using `leadingWidthRatio`. When `fixedTwoColumnHeight` is provided, both columns are sized independently
/// to that exact viewport height so height changes inside one column never stretch or shift the other column.
/// Otherwise both columns match at least `minTwoColumnHeight`. Below `breakpoint`, all subviews stack
/// vertically in a single column.
struct AdaptiveTwoColumnLayout: Layout {
    var breakpoint: CGFloat = MainWindowLayoutMetrics.twoColumnContentBreakpoint
    var columnSpacing: CGFloat = MainWindowLayoutMetrics.columnSpacing
    var stackSpacing: CGFloat = MainWindowLayoutMetrics.stackSpacing
    var leadingWidthRatio: CGFloat = MainWindowLayoutMetrics.leadingColumnWidthRatio
    var minTwoColumnHeight: CGFloat = 0
    var fixedTwoColumnHeight: CGFloat? = nil

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard !subviews.isEmpty else {
            return .zero
        }

        let fallbackWidth = MainWindowLayoutMetrics.defaultWidth - MainWindowLayoutMetrics.contentHorizontalPadding * 2
        let availableWidth = max(1, proposal.width ?? fallbackWidth)

        if subviews.count == 2,
            MainWindowLayoutMetrics.isTwoColumn(contentWidth: availableWidth, breakpoint: breakpoint)
        {
            if let fixedTwoColumnHeight, fixedTwoColumnHeight.isFinite, fixedTwoColumnHeight > 0 {
                return CGSize(width: availableWidth, height: fixedTwoColumnHeight)
            }
            let widths = MainWindowLayoutMetrics.columnWidths(
                contentWidth: availableWidth,
                spacing: columnSpacing,
                leadingWidthRatio: leadingWidthRatio
            )
            let leadingSize = subviews[0].sizeThatFits(ProposedViewSize(width: widths.leading, height: nil))
            let trailingSize = subviews[1].sizeThatFits(ProposedViewSize(width: widths.trailing, height: nil))
            let safeMinHeight = minTwoColumnHeight.isFinite ? max(0, minTwoColumnHeight) : 0
            let height = max(leadingSize.height, trailingSize.height, safeMinHeight)
            return CGSize(width: availableWidth, height: height)
        }

        var totalHeight: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            let subviewSize = subview.sizeThatFits(ProposedViewSize(width: availableWidth, height: nil))
            totalHeight += subviewSize.height
            if index + 1 < subviews.count {
                totalHeight += stackSpacing
            }
        }
        return CGSize(width: availableWidth, height: totalHeight)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard !subviews.isEmpty else {
            return
        }

        let availableWidth = max(1, bounds.width)

        if subviews.count == 2,
            MainWindowLayoutMetrics.isTwoColumn(contentWidth: availableWidth, breakpoint: breakpoint)
        {
            let widths = MainWindowLayoutMetrics.columnWidths(
                contentWidth: availableWidth,
                spacing: columnSpacing,
                leadingWidthRatio: leadingWidthRatio
            )
            let columnHeight: CGFloat
            if let fixedTwoColumnHeight, fixedTwoColumnHeight.isFinite, fixedTwoColumnHeight > 0 {
                columnHeight = fixedTwoColumnHeight
            } else {
                columnHeight = bounds.height
            }
            let leadingProposal = ProposedViewSize(width: widths.leading, height: columnHeight)
            let trailingProposal = ProposedViewSize(width: widths.trailing, height: columnHeight)

            subviews[0].place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                anchor: .topLeading,
                proposal: leadingProposal
            )
            subviews[1].place(
                at: CGPoint(x: bounds.minX + widths.leading + columnSpacing, y: bounds.minY),
                anchor: .topLeading,
                proposal: trailingProposal
            )
            return
        }

        var currentY = bounds.minY
        for (index, subview) in subviews.enumerated() {
            let subviewProposal = ProposedViewSize(width: availableWidth, height: nil)
            let measured = subview.sizeThatFits(subviewProposal)
            subview.place(
                at: CGPoint(x: bounds.minX, y: currentY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: availableWidth, height: measured.height)
            )
            currentY += measured.height
            if index + 1 < subviews.count {
                currentY += stackSpacing
            }
        }
    }
}

/// Preference key propagating measured banner/section frames for layout verification.
struct MainWindowLayoutElementFramesKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

extension View {
    func reportMainWindowLayoutFrame(_ id: String) -> some View {
        background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: MainWindowLayoutElementFramesKey.self,
                    value: [id: proxy.frame(in: .global)]
                )
            }
        )
    }
}
