import AppKit
import PhaslitApplication
import PhaslitDSP
import SwiftUI
import Testing

@testable import PhaslitApp

@Suite("Design System Tests", .serialized)
@MainActor
struct DesignSystemTests {
    @Test("DesignTokens layout metrics satisfy docs/design.md geometry invariants")
    func layoutMetricsInvariants() {
        #expect(DesignTokens.Layout.defaultWidth == 900)
        #expect(DesignTokens.Layout.defaultHeight == 680)
        #expect(DesignTokens.Layout.minWidth == 520)
        #expect(DesignTokens.Layout.minHeight == 620)
        #expect(DesignTokens.Layout.twoColumnBreakpoint == 760)
        #expect(DesignTokens.Layout.sourceDockHeight == 232)
        #expect(DesignTokens.Layout.minSpectrumCardHeight == 244)
        #expect(DesignTokens.Layout.statusBadgeWidth == 104)
        #expect(DesignTokens.Layout.bypassButtonWidth == 124)
        #expect(DesignTokens.Layout.primaryActionWidth == 124)
        #expect(DesignTokens.Layout.footerLatencyPillWidth == 112)
        #expect(DesignTokens.Layout.footerLatencyPillHeight == 20)

        // Verify minHeight viewport still leaves >= minSpectrumCardHeight (docs/design.md Section 3.1).
        let minViewportHeight =
            DesignTokens.Layout.minHeight
            - DesignTokens.Layout.headerHeight
            - DesignTokens.Layout.footerHeight
            - 2
        let minSpectrumHeight = DesignTokens.Layout.spectrumCardHeight(forViewportHeight: minViewportHeight)
        #expect(minSpectrumHeight == 250)
        #expect(minSpectrumHeight >= DesignTokens.Layout.minSpectrumCardHeight)

        // Verify defaultHeight viewport yields 310 pt spectrum card height.
        let defaultViewportHeight =
            DesignTokens.Layout.defaultHeight
            - DesignTokens.Layout.headerHeight
            - DesignTokens.Layout.footerHeight
            - 2
        #expect(DesignTokens.Layout.spectrumCardHeight(forViewportHeight: defaultViewportHeight) == 310)

        // Verify clamping and non-finite guards.
        #expect(
            DesignTokens.Layout.spectrumCardHeight(forViewportHeight: 100)
                == DesignTokens.Layout.minSpectrumCardHeight
        )
        #expect(
            DesignTokens.Layout.spectrumCardHeight(forViewportHeight: .nan)
                == DesignTokens.Layout.minSpectrumCardHeight
        )
    }

    @Test("DesignTokens spacing, radius, and status symbols cover all operational states")
    func spacingRadiusAndStatusSymbols() {
        #expect(DesignTokens.Spacing.xxs == 4)
        #expect(DesignTokens.Spacing.xs == 6)
        #expect(DesignTokens.Spacing.sm == 8)
        #expect(DesignTokens.Spacing.md == 12)
        #expect(DesignTokens.Spacing.lg == 16)

        #expect(DesignTokens.Radius.card == 10)
        #expect(DesignTokens.Radius.plot == 8)
        #expect(DesignTokens.Radius.overlay == 10)
        #expect(DesignTokens.Radius.control == 6)
        #expect(DesignTokens.Radius.borderWidth == 1)

        let statuses: [OperationalStatus] = [.stopped, .active, .bypassed, .reconfiguring, .paused]
        let symbols = Set(statuses.map { DesignTokens.Status.symbolName(for: $0) })
        #expect(symbols.count == statuses.count)
        for status in statuses {
            #expect(!DesignTokens.Status.symbolName(for: status).isEmpty)
        }
    }

    @Test("FloatingNoticeOverlay visibility reflects non-empty notice and error payloads")
    func floatingNoticeOverlayVisibility() {
        let empty = FloatingNoticeOverlay()
        #expect(!empty.hasVisibleItem)

        let blankStrings = FloatingNoticeOverlay(statusNotice: "", errorMessage: "")
        #expect(!blankStrings.hasVisibleItem)

        let noticeOnly = FloatingNoticeOverlay(statusNotice: "Output switched")
        #expect(noticeOnly.hasVisibleItem)

        let errorOnly = FloatingNoticeOverlay(errorMessage: "Device init failed")
        #expect(errorOnly.hasVisibleItem)

        let uiState = FloatingNoticeOverlayUIState()
        #expect(!uiState.isErrorDetailPresented)
        uiState.isErrorDetailPresented = true
        #expect(uiState.isErrorDetailPresented)

        let hoverCallbackInvoked = HoverStateBox()
        let withUIState = FloatingNoticeOverlay(
            statusNotice: "Output switched",
            errorMessage: "Device init failed",
            uiState: uiState,
            onNoticeHoverChanged: { isHovering in
                hoverCallbackInvoked.lastValue = isHovering
            }
        )
        #expect(withUIState.hasVisibleItem)
        withUIState.onNoticeHoverChanged?(true)
        #expect(hoverCallbackInvoked.lastValue == true)
        withUIState.onNoticeHoverChanged?(false)
        #expect(hoverCallbackInvoked.lastValue == false)
    }

    @Test("Shared design primitive components render cleanly offscreen in Light and Dark appearances")
    func sharedComponentsRenderInBothAppearances() throws {
        let size = CGSize(width: 560, height: 400)
        var panValue: Float = -0.35
        var filterSliderValue: Double = 0.5
        let uiState = FloatingNoticeOverlayUIState()

        for appearance in [NSAppearance.Name.aqua, NSAppearance.Name.darkAqua] {
            let showcase = VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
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
                            value: Binding(get: { panValue }, set: { panValue = $0 }),
                            in: SpatialParameters.panRange,
                            formattedValue: "L35",
                            valueMinWidth: DesignTokens.Typography.NumericMinWidth.pan,
                            isDefault: false,
                            resetTitle: "中央",
                            onReset: { panValue = 0 }
                        )
                        ParameterSliderRow(
                            label: "HPF",
                            value: Binding(get: { filterSliderValue }, set: { filterSliderValue = $0 }),
                            in: 0.0...1.0,
                            step: 0.5,
                            formattedValue: "200 Hz",
                            valueMinWidth: DesignTokens.Typography.NumericMinWidth.frequency
                        )
                    }
                }

                FloatingNoticeOverlay(
                    statusNotice: "出力先を「Studio Headphones」へ切り替えました。",
                    errorMessage: "オーディオデバイスの再初期化に失敗しました。",
                    errorRecoverySuggestion: "出力デバイスの接続を確認してから再試行してください。",
                    uiState: uiState
                )
            }
            .padding(DesignTokens.Spacing.lg)

            let host = OffscreenRenderHost(
                rootView: showcase,
                appearanceName: appearance,
                size: size
            )
            defer { host.tearDown() }
            host.pumpRunLoop(for: 0.1)

            let pngData = try host.capturePNG()
            #expect(pngData.count > 1_024)
            OffscreenTestFixtures.assertValidPNG(
                pngData,
                expectedSize: size,
                sceneName: "design-components-\(appearance.rawValue)"
            )
        }
    }

    @Test("StatusBadge maintains identical 104x24 pt bounds across all five operational statuses")
    func statusBadgeFrameRemainsInvariantAcrossStatuses() throws {
        let statuses: [OperationalStatus] = [.stopped, .active, .bypassed, .reconfiguring, .paused]
        let expectedWidth = DesignTokens.Layout.statusBadgeWidth
        let expectedHeight: CGFloat = 24

        for status in statuses {
            let recorder = BadgeFrameRecorder()
            let view = StatusBadge(status: status)
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: BadgeFramePreferenceKey.self,
                            value: proxy.size
                        )
                    }
                )
                .onPreferenceChange(BadgeFramePreferenceKey.self) { size in
                    recorder.size = size
                }

            let host = OffscreenRenderHost(
                rootView: view,
                appearanceName: .aqua,
                size: CGSize(width: 160, height: 60)
            )
            defer { host.tearDown() }
            host.pumpRunLoop(for: 0.05)

            let measured = try #require(recorder.size, "Missing size for status \(status)")
            #expect(
                abs(measured.width - expectedWidth) <= 1.0,
                "StatusBadge width shifted for \(status): \(measured.width) vs \(expectedWidth)"
            )
            #expect(
                abs(measured.height - expectedHeight) <= 1.0,
                "StatusBadge height shifted for \(status): \(measured.height) vs \(expectedHeight)"
            )
        }
    }
}

private final class HoverStateBox {
    var lastValue: Bool?
}

private final class BadgeFrameRecorder {
    var size: CGSize?
}

private struct BadgeFramePreferenceKey: PreferenceKey {
    static let defaultValue: CGSize? = nil

    static func reduce(value: inout CGSize?, nextValue: () -> CGSize?) {
        if let next = nextValue() {
            value = next
        }
    }
}
