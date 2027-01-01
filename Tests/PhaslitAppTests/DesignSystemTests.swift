import AppKit
import PhaslitApplication
import PhaslitDSP
import PhaslitLocalization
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
        #expect(DesignTokens.Layout.statusBadgeWidth == 120)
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

    @Test(
        "DesignTokens inspector tab surface tokens remain distinct across Light and Dark appearances",
        arguments: [(ColorScheme.light, false), (ColorScheme.dark, true)]
    )
    func inspectorTabSurfaceTokens(scheme: ColorScheme, expectsVisibleBorder: Bool) {
        // When
        let track = DesignTokens.Surface.tabTrack(for: scheme)
        let selected = DesignTokens.Surface.tabSelected(for: scheme)
        let border = DesignTokens.Surface.tabSelectedBorder(for: scheme)

        // Then
        #expect(track != selected)
        #expect((border != .clear) == expectsVisibleBorder)
    }

    struct OverlayVisibilityCase: Sendable, CustomTestStringConvertible {
        let label: String
        let statusNotice: String?
        let errorMessage: String?
        let expectedVisible: Bool

        var testDescription: String { label }
    }

    @Test(
        "FloatingNoticeOverlay visibility reflects non-empty notice and error payloads",
        arguments: [
            OverlayVisibilityCase(
                label: "both nil -> hidden", statusNotice: nil, errorMessage: nil, expectedVisible: false),
            OverlayVisibilityCase(
                label: "both empty -> hidden", statusNotice: "", errorMessage: "", expectedVisible: false),
            OverlayVisibilityCase(
                label: "notice only -> visible", statusNotice: "Output switched", errorMessage: nil,
                expectedVisible: true),
            OverlayVisibilityCase(
                label: "error only -> visible", statusNotice: nil, errorMessage: "Device init failed",
                expectedVisible: true),
            OverlayVisibilityCase(
                label: "notice and error -> visible", statusNotice: "Output switched",
                errorMessage: "Device init failed", expectedVisible: true),
        ]
    )
    func floatingNoticeOverlayVisibility(testCase: OverlayVisibilityCase) {
        // When
        let overlay = FloatingNoticeOverlay(
            statusNotice: testCase.statusNotice,
            errorMessage: testCase.errorMessage
        )

        // Then
        #expect(overlay.hasVisibleItem == testCase.expectedVisible)
    }

    @Test("FloatingNoticeOverlay surfaces available updates, invokes callbacks, and announces once per tag")
    func floatingNoticeOverlayUpdateNoticeAndAnnouncements() throws {
        let updateURL = try #require(
            URL(string: "https://github.com/shota-kamezawa/phaslit/releases/tag/v0.12.0")
        )
        let update = AvailableAppUpdate(
            version: StableSemanticVersion(major: 0, minor: 12, patch: 0),
            tagName: "v0.12.0",
            releasePageURL: updateURL
        )

        var openedCount = 0
        var dismissedCount = 0
        let overlay = FloatingNoticeOverlay(
            availableUpdate: update,
            onOpenUpdateReleasePage: { openedCount += 1 },
            onDismissUpdateNotice: { dismissedCount += 1 }
        )
        #expect(overlay.hasVisibleItem)
        overlay.onOpenUpdateReleasePage()
        overlay.onDismissUpdateNotice()
        #expect(openedCount == 1)
        #expect(dismissedCount == 1)

        var announcements: [(String, FloatingNoticeAnnouncementPriority)] = []
        let uiState = FloatingNoticeOverlayUIState(
            announcementPoster: { message, priority in
                announcements.append((message, priority))
            }
        )
        PhaslitL10n.withLanguage(.en) {
            uiState.syncAvailableUpdate(update)
            uiState.syncAvailableUpdate(update)
            uiState.syncAvailableUpdate(nil)
        }
        #expect(announcements.count == 1)
        #expect(announcements[0].0.contains("v0.12.0"))
        #expect(announcements[0].1 == .default)
    }

    @Test("FloatingNoticeOverlay forwards hover callbacks and exposes default auto-dismiss duration")
    func floatingNoticeOverlayCallbacksAndState() {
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
        // Verify hover and VoiceOver pause controls + VoiceOver announcement priorities.
        #expect(FloatingNoticeOverlayUIState.defaultAutoDismissDuration == 4.0)
    }

    @Test(
        "FloatingNoticeOverlayUIState auto-dismisses status notices, pauses on hover or VoiceOver focus, and announces priorities"
    )
    func floatingNoticeOverlayAutoDismissAndAnnouncements() {
        var announcements: [(message: String, priority: FloatingNoticeAnnouncementPriority)] = []
        var autoDismissCount = 0

        let uiState = FloatingNoticeOverlayUIState(
            autoDismissDuration: 0.05,
            announcementPoster: { message, priority in
                announcements.append((message: message, priority: priority))
            }
        )

        func pumpMainRunLoop(for duration: TimeInterval) {
            let deadline = Date().addingTimeInterval(duration)
            while Date() < deadline {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
            }
        }

        func waitForMainRunLoop(timeout: TimeInterval, until condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while !condition() && Date() < deadline {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
            }
            return condition()
        }

        // 1. Showing a status notice announces with default priority and auto-dismisses after duration.
        uiState.syncStatusNotice("Output switched to USB DAC") {
            autoDismissCount += 1
        }
        #expect(uiState.isAutoDismissScheduled)
        #expect(announcements.count == 1)
        #expect(announcements[0].message == "Output switched to USB DAC")
        #expect(announcements[0].priority == .default)

        // Duplicate sync with the same message must not emit a duplicate announcement.
        uiState.syncStatusNotice("Output switched to USB DAC") {
            autoDismissCount += 1
        }
        #expect(announcements.count == 1)

        #expect(waitForMainRunLoop(timeout: 2.0) { autoDismissCount == 1 })
        uiState.syncStatusNotice(nil) {}

        // 2. Pointer hover pauses auto-dismiss until hover ends.
        uiState.syncStatusNotice("Fallback to Built-in Speakers") {
            autoDismissCount += 1
        }
        #expect(announcements.count == 2)
        uiState.setNoticeHovered(true)
        #expect(uiState.isAutoDismissPaused)
        #expect(!uiState.isAutoDismissScheduled)
        pumpMainRunLoop(for: 0.10)
        #expect(autoDismissCount == 1)

        // VoiceOver focus also keeps auto-dismiss paused even after hover ends.
        uiState.setNoticeAccessibilityFocused(true)
        uiState.setNoticeHovered(false)
        #expect(uiState.isAutoDismissPaused)
        #expect(!uiState.isAutoDismissScheduled)
        pumpMainRunLoop(for: 0.10)
        #expect(autoDismissCount == 1)

        // Leaving VoiceOver focus resumes auto-dismiss.
        uiState.setNoticeAccessibilityFocused(false)
        #expect(!uiState.isAutoDismissPaused)
        #expect(uiState.isAutoDismissScheduled)
        #expect(waitForMainRunLoop(timeout: 2.0) { autoDismissCount == 2 })
        uiState.syncStatusNotice(nil) {}

        // 3. Errors announce with high priority, never auto-dismiss, and close detail popover when cleared.
        uiState.syncErrorMessage("Audio session failed")
        #expect(announcements.count == 3)
        #expect(announcements[2].message == "Audio session failed")
        #expect(announcements[2].priority == .high)
        uiState.isErrorDetailPresented = true
        pumpMainRunLoop(for: 0.10)
        #expect(uiState.isErrorDetailPresented)
        #expect(autoDismissCount == 2)

        uiState.syncErrorMessage(nil)
        #expect(!uiState.isErrorDetailPresented)
        #expect(announcements.count == 3)

        // 4. Closing while hovered clears pause state and re-allows announcing the same notice.
        uiState.syncStatusNotice("Fallback repeated") {
            autoDismissCount += 1
        }
        #expect(announcements.count == 4)
        uiState.setNoticeHovered(true)
        #expect(uiState.isNoticeHovered)
        uiState.syncStatusNotice(nil) {}
        #expect(!uiState.isNoticeHovered)
        #expect(!uiState.isNoticeAccessibilityFocused)
        uiState.syncStatusNotice("Fallback repeated") {
            autoDismissCount += 1
        }
        #expect(announcements.count == 5)
        #expect(announcements[4].priority == .default)
        #expect(uiState.isAutoDismissScheduled)
        #expect(waitForMainRunLoop(timeout: 2.0) { autoDismissCount == 3 })

        // 5. Replacing an active notice cancels the previous timer and announces the replacement.
        var replacementAnnouncements: [(message: String, priority: FloatingNoticeAnnouncementPriority)] = []
        var firstNoticeDismissCount = 0
        var replacementNoticeDismissCount = 0
        let replacementState = FloatingNoticeOverlayUIState(
            autoDismissDuration: 0.25,
            announcementPoster: { message, priority in
                replacementAnnouncements.append((message: message, priority: priority))
            }
        )
        replacementState.syncStatusNotice("First notice") {
            firstNoticeDismissCount += 1
        }
        #expect(replacementAnnouncements.count == 1)
        #expect(replacementState.isAutoDismissScheduled)
        replacementState.syncStatusNotice("Replacement notice") {
            replacementNoticeDismissCount += 1
        }
        #expect(replacementAnnouncements.count == 2)
        #expect(replacementAnnouncements[1].message == "Replacement notice")
        #expect(replacementAnnouncements[1].priority == .default)
        #expect(replacementState.isAutoDismissScheduled)
        #expect(waitForMainRunLoop(timeout: 2.0) { replacementNoticeDismissCount == 1 })
        #expect(firstNoticeDismissCount == 0)
        replacementState.syncStatusNotice(nil) {}

        // 6. Re-triggering the same error after clearing emits a new high-priority announcement.
        uiState.syncErrorMessage("Audio session failed")
        #expect(announcements.count == 6)
        #expect(announcements[5].message == "Audio session failed")
        #expect(announcements[5].priority == .high)
        uiState.syncErrorMessage(nil)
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
                        HorizontalAxisTicksView(
                            labels: PhaslitFormatting.horizontalAxisTickLabels(for: .motion)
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

    @Test(
        "StatusBadge maintains identical 120x24 pt bounds across all five operational statuses in English and Japanese",
        arguments: [OperationalStatus.stopped, .active, .bypassed, .reconfiguring, .paused]
    )
    func statusBadgeFrameRemainsInvariantAcrossStatuses(status: OperationalStatus) throws {
        // Given
        let expectedWidth = DesignTokens.Layout.statusBadgeWidth
        let expectedHeight: CGFloat = 24
        for language in [PhaslitLanguage.en, .ja] {
            try PhaslitL10n.withLanguage(language) {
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

                // When
                let host = OffscreenRenderHost(
                    rootView: view,
                    appearanceName: .aqua,
                    size: CGSize(width: 160, height: 60)
                )
                defer { host.tearDown() }
                host.pumpRunLoop(for: 0.05)

                // Then
                let measured = try #require(
                    recorder.size, "Missing size for status \(status) [\(language.rawValue)]"
                )
                #expect(
                    abs(measured.width - expectedWidth) <= 1.0,
                    "StatusBadge width shifted for \(status) [\(language.rawValue)]: \(measured.width) vs \(expectedWidth)"
                )
                #expect(
                    abs(measured.height - expectedHeight) <= 1.0,
                    "StatusBadge height shifted for \(status) [\(language.rawValue)]: \(measured.height) vs \(expectedHeight)"
                )
            }
        }
    }
    @Test("OffscreenThemeIsolation pins standard macOS accent keys without dropping existing argumentDomain entries")
    func offscreenThemeIsolationPreservesExistingArgumentDomainEntries() {
        // Given
        let defaults = UserDefaults.standard
        let originalDomain = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defer {
            if originalDomain.isEmpty {
                defaults.removeVolatileDomain(forName: UserDefaults.argumentDomain)
            } else {
                defaults.setVolatileDomain(originalDomain, forName: UserDefaults.argumentDomain)
            }
        }

        let sentinelKey = "phaslit.offscreenThemeTest.sentinel"
        var seededDomain = originalDomain
        seededDomain[sentinelKey] = "preserved"
        seededDomain["AppleAccentColor"] = 5
        defaults.setVolatileDomain(seededDomain, forName: UserDefaults.argumentDomain)

        // When
        OffscreenThemeIsolation.applyStandardMacOSTheme(to: defaults)

        // Then
        let updated = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        #expect(updated[sentinelKey] as? String == "preserved")
        #expect(updated["AppleAccentColor"] as? Int == OffscreenThemeIsolation.standardAccentColorValue)
        #expect(updated["AppleAquaColorVariant"] as? Int == OffscreenThemeIsolation.standardAquaColorVariantValue)
        #expect(updated["AppleHighlightColor"] as? String == OffscreenThemeIsolation.standardHighlightColorValue)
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
