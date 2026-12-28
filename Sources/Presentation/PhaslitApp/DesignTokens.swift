import AppKit
import PhaslitApplication
import SwiftUI

/// Centralized UI design tokens for `PhaslitApp` aligned 1:1 with `docs/design.md`.
///
/// Uses Pure SwiftUI and macOS system semantic colors and materials by default so every
/// surface, status accent, spacing step, corner radius, and typographic role adapts
/// cleanly to both Light and Dark appearances.
enum DesignTokens {
    // MARK: - Surface & Border Tokens (docs/design.md Section 5.1)

    enum Surface {
        /// Standard macOS window background.
        static var window: Color {
            Color(nsColor: .windowBackgroundColor)
        }

        /// High-contrast dark backdrop shared by the 2D spectrum map and 1D curve plot (#0D121A).
        static var plot: Color {
            Color(red: 0.05, green: 0.07, blue: 0.10)
        }

        /// Primary section card fill adapted to Light and Dark appearances.
        static func card(for colorScheme: ColorScheme) -> Color {
            switch colorScheme {
            case .dark:
                return Color.white.opacity(0.06)
            case .light:
                return Color(nsColor: .controlBackgroundColor)
            @unknown default:
                return Color(nsColor: .controlBackgroundColor)
            }
        }

        /// Translucent material for floating notices, popovers, and drop guidance overlays.
        static var elevatedMaterial: Material {
            .regularMaterial
        }

        /// Subtle fill for auxiliary slots and badge backgrounds.
        static func subtle(for colorScheme: ColorScheme) -> Color {
            switch colorScheme {
            case .dark:
                return Color.secondary.opacity(0.18)
            case .light:
                return Color.secondary.opacity(0.12)
            @unknown default:
                return Color.secondary.opacity(0.12)
            }
        }

        /// Subtle 1 pt card and container border stroke.
        static func borderSubtle(for colorScheme: ColorScheme) -> Color {
            switch colorScheme {
            case .dark:
                return Color.white.opacity(0.09)
            case .light:
                return Color(nsColor: .separatorColor).opacity(0.45)
            @unknown default:
                return Color(nsColor: .separatorColor).opacity(0.45)
            }
        }

        /// Track background behind segmented inspector tabs.
        static func tabTrack(for colorScheme: ColorScheme) -> Color {
            switch colorScheme {
            case .dark:
                return Color.white.opacity(0.06)
            case .light:
                return Color.secondary.opacity(0.12)
            @unknown default:
                return Color.secondary.opacity(0.12)
            }
        }

        /// Fill color for the selected inspector tab capsule.
        static func tabSelected(for colorScheme: ColorScheme) -> Color {
            switch colorScheme {
            case .dark:
                return Color.white.opacity(0.16)
            case .light:
                return Color(nsColor: .controlBackgroundColor)
            @unknown default:
                return Color(nsColor: .controlBackgroundColor)
            }
        }

        /// Subtle border separating the selected inspector tab in Dark appearance.
        static func tabSelectedBorder(for colorScheme: ColorScheme) -> Color {
            switch colorScheme {
            case .dark:
                return Color.white.opacity(0.10)
            case .light:
                return .clear
            @unknown default:
                return .clear
            }
        }
    }

    // MARK: - Semantic Status Color Tokens (docs/design.md Section 5.2)

    enum Status {
        static let active: Color = .green
        static let bypass: Color = .indigo
        static let paused: Color = .yellow
        static let reconfiguring: Color = .blue
        static let stopped: Color = .secondary
        static let notice: Color = .blue
        static let warning: Color = .orange
        static let error: Color = .red
        static let maskIsolate: Color = .cyan
        static let maskCut: Color = .pink

        /// Returns the semantic accent color for an operational status.
        static func tint(for status: OperationalStatus) -> Color {
            switch status {
            case .stopped:
                return stopped
            case .active:
                return active
            case .bypassed:
                return bypass
            case .reconfiguring:
                return reconfiguring
            case .paused:
                return paused
            }
        }

        /// Returns the translucent badge fill color for an operational status.
        static func badgeBackground(for status: OperationalStatus, colorScheme: ColorScheme) -> Color {
            let opacity: Double = colorScheme == .dark ? 0.22 : 0.16
            switch status {
            case .stopped:
                return Surface.subtle(for: colorScheme)
            case .active:
                return active.opacity(opacity)
            case .bypassed:
                return bypass.opacity(opacity)
            case .reconfiguring:
                return reconfiguring.opacity(opacity)
            case .paused:
                return paused.opacity(opacity)
            }
        }

        /// Returns an SF Symbol pairing so status is never communicated by color alone.
        static func symbolName(for status: OperationalStatus) -> String {
            switch status {
            case .stopped:
                return "circle"
            case .active:
                return "circle.fill"
            case .bypassed:
                return "arrow.triangle.branch"
            case .reconfiguring:
                return "arrow.triangle.2.circlepath"
            case .paused:
                return "pause.fill"
            }
        }
    }

    // MARK: - Spacing Scale (4 pt grid with 6 pt inline half-step, docs/design.md Section 5.3)

    enum Spacing {
        static let xxs: CGFloat = 4
        static let xs: CGFloat = 6
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
    }

    // MARK: - Corner Radii & Stroke Widths (docs/design.md Section 5.3)

    enum Radius {
        static let card: CGFloat = 10
        static let plot: CGFloat = 8
        static let overlay: CGFloat = 10
        static let control: CGFloat = 6
        static let borderWidth: CGFloat = 1
    }

    // MARK: - Typography & Monospaced Numeric Readout Widths (docs/design.md Section 5.3)

    enum Typography {
        static let windowTitle: Font = .title3.weight(.semibold)
        static let sectionHeader: Font = .subheadline.weight(.semibold)
        static let parameterLabel: Font = .subheadline.weight(.medium)
        static let caption: Font = .caption
        static let caption2: Font = .caption2
        static let numericCaption: Font = .caption.monospacedDigit()
        static let numericCaption2: Font = .caption2.monospacedDigit()

        /// Minimum widths preventing horizontal jitter for monospaced numeric readouts.
        enum NumericMinWidth {
            static let pan: CGFloat = 60
            static let gain: CGFloat = 60
            static let time: CGFloat = 42
            static let semitone: CGFloat = 54
            static let speed: CGFloat = 44
            static let frequency: CGFloat = 64
        }
    }

    // MARK: - Target Layout Metrics (docs/design.md Section 3.1)

    enum Layout {
        static let defaultWidth: CGFloat = 900
        static let defaultHeight: CGFloat = 680
        static let minWidth: CGFloat = 520
        static let minHeight: CGFloat = 620
        static let twoColumnBreakpoint: CGFloat = 760
        static let leadingColumnWidthRatio: CGFloat = 0.55
        static let contentHorizontalPadding: CGFloat = 16
        static let contentVerticalPadding: CGFloat = 12
        static let columnSpacing: CGFloat = 12
        static let sectionSpacing: CGFloat = 12
        static let headerHeight: CGFloat = 48
        static let footerHeight: CGFloat = 52
        static let sourceDockHeight: CGFloat = 232
        static let spectrumPlotMinHeight: CGFloat = 168
        static let minSpectrumCardHeight: CGFloat = 244
        static let statusBadgeWidth: CGFloat = 104
        static let bypassButtonWidth: CGFloat = 124
        static let primaryActionWidth: CGFloat = 124
        static let footerLatencyPillWidth: CGFloat = 112
        static let footerLatencyPillHeight: CGFloat = 20
        static let overlayMaxWidth: CGFloat = 360
        static let overlayStackSpacing: CGFloat = 8

        /// Computes the pure, right-pane-independent spectrum card height for two-column mode.
        static func spectrumCardHeight(forViewportHeight viewportHeight: CGFloat) -> CGFloat {
            guard viewportHeight.isFinite else {
                return minSpectrumCardHeight
            }
            let available = viewportHeight - contentVerticalPadding * 2 - sourceDockHeight - sectionSpacing
            return max(minSpectrumCardHeight, available)
        }
    }
}
