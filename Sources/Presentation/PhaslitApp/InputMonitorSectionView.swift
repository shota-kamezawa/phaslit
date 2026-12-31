import PhaslitApplication
import PhaslitLocalization
import SwiftUI

/// Dedicated inspector tab content for low-latency hardware input monitoring.
///
/// Always displays full controls inside the Input Monitor inspector tab (no collapse toggle);
/// low-frequency buffer size selection lives in `SettingsView` (`⌘,`).
struct InputMonitorSectionView: View {
    @Bindable var monitor: InputMonitorViewModel

    private static let feedbackWarningSlotHeight: CGFloat = 56

    var body: some View {
        SurfaceCard {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                headerRow

                if monitor.shouldShowPermissionGuidance {
                    permissionGuidanceView
                } else {
                    deviceSelectionRow
                    channelRoutingRow
                    Divider()
                    gainAndLevelSection
                    Divider()
                    latencySummaryRow
                    feedbackWarningSlot
                }
            }
        }
    }

    // MARK: - Header Row

    private var headerRow: some View {
        SectionHeader(PhaslitL10n.string("inputMonitor.title")) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                statusIndicator
                    .frame(width: 14, height: 14, alignment: .center)
                Toggle(PhaslitL10n.string("inputMonitor.title"), isOn: monitoringToggleBinding)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .disabled(monitor.isRequestingPermission)
                    .help(
                        PhaslitL10n.string(
                            monitor.isActive ? "inputMonitor.toggle.stop.help" : "inputMonitor.toggle.start.help"))
            }
        }
        .reportMainWindowLayoutFrame("inputMonitorHeader")
    }

    @ViewBuilder
    private var statusIndicator: some View {
        if monitor.isReconfiguring {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.7)
        } else if monitor.isRunning {
            Circle()
                .fill(monitor.levelDisplay.isClipping ? DesignTokens.Status.error : DesignTokens.Status.active)
                .frame(width: 8, height: 8)
        } else if monitor.shouldShowPermissionGuidance || monitor.hasFeedbackRisk {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(DesignTokens.Typography.caption2)
                .foregroundStyle(DesignTokens.Status.warning)
        }
    }

    // MARK: - Microphone Permission Guidance

    private var permissionGuidanceView: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(DesignTokens.Status.warning)
                    .font(.subheadline)
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                    Text(PhaslitL10n.string("permission.mic.title"))
                        .font(DesignTokens.Typography.sectionHeader)
                    Text(PhaslitL10n.string("permission.mic.description"))
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let detailMessage = monitor.errorMessage, !detailMessage.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text(detailMessage)
                        .font(DesignTokens.Typography.caption2)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if let recovery = monitor.errorRecoverySuggestion, !recovery.isEmpty {
                        Text(recovery)
                            .font(DesignTokens.Typography.caption2)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.leading, 22)
            }

            HStack(spacing: DesignTokens.Spacing.sm) {
                Button {
                    monitor.openMicrophoneSettings()
                } label: {
                    Label(PhaslitL10n.string("permission.openSystemSettings"), systemImage: "gearshape")
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Status.warning)
                .controlSize(.small)
                .accessibilityLabel(PhaslitL10n.string("permission.mic.openSettings.accessibility"))

                Button {
                    monitor.retryAfterPermissionGrant()
                } label: {
                    Label(PhaslitL10n.string("common.retry"), systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(PhaslitL10n.string("permission.mic.retry.accessibility"))
            }
            .padding(.leading, 22)
        }
        .padding(DesignTokens.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            DesignTokens.Status.warning.opacity(0.11),
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.plot)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.plot)
                .strokeBorder(DesignTokens.Status.warning.opacity(0.35), lineWidth: DesignTokens.Radius.borderWidth)
        )
        .reportMainWindowLayoutFrame("inputMonitorPermissionGuidance")
    }

    // MARK: - Input Device & Routing

    private var deviceSelectionRow: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
            HStack {
                Text(PhaslitL10n.string("inputMonitor.device.title"))
                    .font(DesignTokens.Typography.parameterLabel)
                Spacer()
                Button {
                    monitor.refreshInputDevices()
                } label: {
                    Label(PhaslitL10n.string("common.refresh"), systemImage: "arrow.clockwise")
                        .font(DesignTokens.Typography.caption2)
                }
                .buttonStyle(.borderless)
                .help(PhaslitL10n.string("inputMonitor.device.refresh.help"))
            }

            if monitor.deviceOptions.isEmpty {
                Text(PhaslitL10n.string("inputMonitor.device.noneAvailable"))
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 2)
            } else {
                Picker(PhaslitL10n.string("inputMonitor.device.title"), selection: inputDeviceSelectionBinding) {
                    ForEach(monitor.deviceOptions) { option in
                        Text(option.label)
                            .tag(option.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var channelRoutingRow: some View {
        HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
            Text(PhaslitL10n.string("inputMonitor.channel.title"))
                .font(DesignTokens.Typography.parameterLabel)
            Spacer(minLength: DesignTokens.Spacing.xxs)
            Picker(PhaslitL10n.string("inputMonitor.channel.title"), selection: channelRoutingBinding) {
                ForEach(monitor.channelOptions) { option in
                    Text(option.displayName)
                        .tag(option.id)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .frame(minWidth: 168, alignment: .trailing)
            .disabled(monitor.deviceOptions.isEmpty)
        }
    }

    // MARK: - Gain & Level Meter

    private var gainAndLevelSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Text(PhaslitL10n.string("inputMonitor.volume.title"))
                    .font(DesignTokens.Typography.parameterLabel)
                Spacer()
                Button {
                    monitor.toggleMuted()
                } label: {
                    Image(systemName: monitor.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(monitor.isMuted ? DesignTokens.Status.warning : .secondary)
                }
                .buttonStyle(.plain)
                .help(
                    PhaslitL10n.string(
                        monitor.isMuted
                            ? "inputMonitor.mute.unmute.help"
                            : "inputMonitor.mute.mute.help"
                    )
                )
                .accessibilityLabel(
                    PhaslitL10n.string(
                        monitor.isMuted
                            ? "inputMonitor.mute.unmute.accessibility" : "inputMonitor.mute.mute.accessibility"))

                Text(monitor.isMuted ? PhaslitL10n.string("inputMonitor.muted") : monitor.formattedGain)
                    .font(DesignTokens.Typography.numericCaption)
                    .foregroundStyle(monitor.isMuted ? DesignTokens.Status.warning : .secondary)
                    .frame(minWidth: 48, alignment: .trailing)
            }

            Slider(
                value: gainBinding,
                in: InputMonitorViewModel.gainRange
            )
            .controlSize(.small)
            .opacity(monitor.isMuted ? 0.55 : 1.0)

            InputMonitorLevelMeterView(
                levelDisplay: monitor.levelDisplay,
                isRunning: monitor.isRunning
            )
        }
    }

    // MARK: - Latency & Fixed-Height Feedback Warning Slot

    private var latencySummaryRow: some View {
        HStack(alignment: .center, spacing: DesignTokens.Spacing.xs) {
            Text(PhaslitL10n.string("inputMonitor.latency.title"))
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: DesignTokens.Spacing.xxs)
            if monitor.isReconfiguring {
                Text(PhaslitL10n.string("status.reconfiguring"))
                    .font(DesignTokens.Typography.caption2)
                    .foregroundStyle(.secondary)
            } else if let presentation = monitor.latencyPresentation {
                LatencyBadgeView(presentation: presentation, uiState: monitor.latencyUIState)
            } else {
                Text(monitor.inactiveBufferEstimateText)
                    .font(DesignTokens.Typography.numericCaption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(height: 22)
    }

    private var feedbackWarningSlot: some View {
        Group {
            if monitor.hasFeedbackRisk {
                HStack(alignment: .top, spacing: DesignTokens.Spacing.xs) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(DesignTokens.Status.warning)
                        .font(DesignTokens.Typography.caption)
                    Text(PhaslitL10n.string("inputMonitor.feedbackWarning"))
                        .font(DesignTokens.Typography.caption2)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(DesignTokens.Spacing.sm)
                .frame(
                    maxWidth: .infinity,
                    minHeight: Self.feedbackWarningSlotHeight,
                    maxHeight: Self.feedbackWarningSlotHeight,
                    alignment: .topLeading
                )
                .background(
                    DesignTokens.Status.warning.opacity(0.11),
                    in: RoundedRectangle(cornerRadius: DesignTokens.Radius.plot)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.plot)
                        .strokeBorder(
                            DesignTokens.Status.warning.opacity(0.35),
                            lineWidth: DesignTokens.Radius.borderWidth
                        )
                }
                .reportMainWindowLayoutFrame("inputMonitorFeedbackWarningBanner")
            } else {
                Color.clear
                    .frame(
                        maxWidth: .infinity, minHeight: Self.feedbackWarningSlotHeight,
                        maxHeight: Self.feedbackWarningSlotHeight
                    )
                    .accessibilityHidden(true)
            }
        }
    }

    // MARK: - Bindings

    private var monitoringToggleBinding: Binding<Bool> {
        Binding(
            get: { monitor.isMonitoringToggleOn },
            set: { monitor.setMonitoringEnabled($0) }
        )
    }

    private var inputDeviceSelectionBinding: Binding<String> {
        Binding(
            get: { monitor.resolvedSelectedInputDeviceUID },
            set: { uid in
                if !uid.isEmpty {
                    monitor.selectInputDevice(uid: uid)
                }
            }
        )
    }

    private var channelRoutingBinding: Binding<String> {
        Binding(
            get: { monitor.selectedChannelOptionID },
            set: { monitor.selectChannelOption(id: $0) }
        )
    }

    private var gainBinding: Binding<Float> {
        Binding(
            get: { monitor.gain },
            set: { monitor.setGain($0) }
        )
    }
}

/// Compact inline input level bar reflecting RMS/peak amplitude and warning/clip thresholds.
internal struct InputMonitorCompactLevelBar: View {
    let levelDisplay: InputMonitorLevelDisplay

    var body: some View {
        let rmsFraction = InputMonitorLevelMeterMath.normalizedLevel(linear: levelDisplay.rms)
        let peakFraction = InputMonitorLevelMeterMath.normalizedLevel(linear: levelDisplay.peak)

        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.22))

                Capsule()
                    .fill(levelDisplay.isClipping ? DesignTokens.Status.error : meterFillColor(for: peakFraction))
                    .frame(width: max(0, width * rmsFraction))

                if peakFraction > 0.02 {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(levelDisplay.isClipping ? DesignTokens.Status.error : Color.primary.opacity(0.75))
                        .frame(width: 2)
                        .offset(x: min(max(0, width * peakFraction - 1), width - 2))
                }
            }
        }
        .frame(width: 48, height: 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(PhaslitL10n.string("inputMonitor.level.accessibility"))
        .accessibilityValue(
            InputMonitorLevelMeterMath.formatPeakDecibels(levelDisplay, isRunning: true)
        )
    }

    private func meterFillColor(for peakFraction: Double) -> Color {
        Self.meterFillColor(for: peakFraction)
    }

    internal static func meterFillColor(for peakFraction: Double) -> Color {
        if peakFraction >= InputMonitorLevelMeterMath.clipThresholdNormalized {
            return DesignTokens.Status.error
        }
        if peakFraction >= InputMonitorLevelMeterMath.warningThresholdNormalized {
            return DesignTokens.Status.warning
        }
        return DesignTokens.Status.active
    }
}

/// Horizontal input level meter with RMS fill, peak marker, dBFS readout, and CLIP indicator.
private struct InputMonitorLevelMeterView: View {
    let levelDisplay: InputMonitorLevelDisplay
    let isRunning: Bool

    var body: some View {
        let rmsFraction = isRunning ? InputMonitorLevelMeterMath.normalizedLevel(linear: levelDisplay.rms) : 0.0
        let peakFraction = isRunning ? InputMonitorLevelMeterMath.normalizedLevel(linear: levelDisplay.peak) : 0.0
        let isClipping = isRunning && levelDisplay.isClipping

        HStack(spacing: DesignTokens.Spacing.xs) {
            GeometryReader { proxy in
                let width = max(proxy.size.width, 1)
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.secondary.opacity(0.18))

                    RoundedRectangle(cornerRadius: 3)
                        .fill(
                            LinearGradient(
                                colors: [
                                    DesignTokens.Status.active,
                                    DesignTokens.Status.active,
                                    DesignTokens.Status.paused,
                                    DesignTokens.Status.warning,
                                    DesignTokens.Status.error,
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .mask(alignment: .leading) {
                            Rectangle()
                                .frame(width: max(0, width * rmsFraction))
                        }

                    if peakFraction > 0.02 {
                        Rectangle()
                            .fill(isClipping ? DesignTokens.Status.error : Color.primary.opacity(0.78))
                            .frame(width: 2)
                            .offset(x: min(max(0, width * peakFraction - 1), width - 2))
                    }
                }
            }
            .frame(height: 8)

            Text(InputMonitorLevelMeterMath.formatPeakDecibels(levelDisplay, isRunning: isRunning))
                .font(DesignTokens.Typography.numericCaption2)
                .foregroundStyle(isClipping ? DesignTokens.Status.error : .secondary)
                .frame(minWidth: 46, alignment: .trailing)

            Text("CLIP")
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(isClipping ? .white : .secondary.opacity(0.5))
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(
                    isClipping ? DesignTokens.Status.error : Color.secondary.opacity(0.15),
                    in: RoundedRectangle(cornerRadius: 3)
                )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(PhaslitL10n.string("inputMonitor.level.accessibility"))
        .accessibilityValue(
            isClipping
                ? PhaslitL10n.format(
                    "inputMonitor.level.clippingValue",
                    InputMonitorLevelMeterMath.formatPeakDecibels(levelDisplay, isRunning: isRunning)
                )
                : InputMonitorLevelMeterMath.formatPeakDecibels(levelDisplay, isRunning: isRunning)
        )
    }
}
