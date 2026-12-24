import PhaslitApplication
import SwiftUI

/// Collapsible card for low-latency hardware input monitoring in the main Phaslit window.
struct InputMonitorSectionView: View {
    @Bindable var monitor: InputMonitorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            headerRow

            if monitor.isExpanded {
                expandedContent
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, monitor.isExpanded ? 10 : 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Header Row (1-Line Compact When Collapsed)

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 8) {
            Button {
                monitor.isExpanded.toggle()
            } label: {
                HStack(alignment: .center, spacing: 6) {
                    Image(systemName: monitor.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    Text("入力モニター")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    statusDot
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(monitor.isExpanded ? "入力モニターを折りたたむ" : "入力モニターを展開")

            Spacer(minLength: 4)

            if !monitor.isExpanded {
                collapsedTelemetryCluster
            }

            Toggle("入力モニター", isOn: monitoringToggleBinding)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .disabled(monitor.isRequestingPermission)
                .help(monitor.isActive ? "入力モニターを停止" : "ハードウェア入力の低遅延モニターを開始")
        }
    }

    @ViewBuilder
    private var statusDot: some View {
        if monitor.isReconfiguring {
            ProgressView()
                .controlSize(.mini)
        } else if monitor.isRunning {
            Circle()
                .fill(monitor.levelDisplay.isClipping ? Color.red : Color.green)
                .frame(width: 7, height: 7)
        } else if monitor.shouldShowPermissionGuidance {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundStyle(.orange)
        }
    }

    @ViewBuilder
    private var collapsedTelemetryCluster: some View {
        if monitor.isReconfiguring {
            Text("再接続中…")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } else if monitor.isRunning {
            InputMonitorCompactLevelBar(levelDisplay: monitor.levelDisplay)
            if let presentation = monitor.latencyPresentation {
                LatencyBadgeView(presentation: presentation, uiState: monitor.latencyUIState)
            }
        } else if monitor.hasFeedbackRisk {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundStyle(.orange)
                .help("内蔵マイクと内蔵出力の組み合わせはハウリングの恐れがあります")
        }
    }

    // MARK: - Expanded Controls

    @ViewBuilder
    private var expandedContent: some View {
        if monitor.shouldShowPermissionGuidance {
            permissionGuidanceBanner
        }

        if monitor.hasFeedbackRisk {
            feedbackWarningBanner
        }

        if let notice = monitor.statusNotice {
            statusNoticeBanner(message: notice)
        }

        if !monitor.shouldShowPermissionGuidance, let errorMessage = monitor.errorMessage {
            errorBanner(message: errorMessage, recoverySuggestion: monitor.errorRecoverySuggestion)
        }

        deviceSelectionRow
        channelRoutingRow
        gainAndLevelSection
        bufferSizeAndLatencySection
    }

    private var permissionGuidanceBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(.orange)
                    .font(.caption)
                VStack(alignment: .leading, spacing: 2) {
                    Text("マイク（オーディオ入力）権限が必要です")
                        .font(.caption.weight(.semibold))
                    Text("「システム設定」＞「プライバシーとセキュリティ」＞「マイク」で Phaslit を許可し、再試行してください。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 6) {
                Button {
                    monitor.openMicrophoneSettings()
                } label: {
                    Label("システム設定を開く", systemImage: "gearshape")
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.mini)

                Button {
                    monitor.retryAfterPermissionGrant()
                } label: {
                    Label("再試行", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            .padding(.leading, 18)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
        )
    }

    private var feedbackWarningBanner: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.caption)
            Text("内蔵マイクと内蔵出力の組み合わせはハウリングの恐れがあります。ヘッドホンの使用や音量調整を推奨します。")
                .font(.caption2)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        .reportMainWindowLayoutFrame("inputMonitorFeedbackWarningBanner")
    }

    private func statusNoticeBanner(message: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(.blue)
                .font(.caption)
            Text(message)
                .font(.caption2)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                monitor.dismissStatusNotice()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("閉じる")
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.blue.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
    }

    private func errorBanner(message: String, recoverySuggestion: String?) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .font(.caption)
            VStack(alignment: .leading, spacing: 2) {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                if let recoverySuggestion, !recoverySuggestion.isEmpty {
                    Text(recoverySuggestion)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            Button {
                monitor.dismissError()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("閉じる")
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }

    private var deviceSelectionRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("入力デバイス")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    monitor.refreshInputDevices()
                } label: {
                    Label("更新", systemImage: "arrow.clockwise")
                        .font(.caption2)
                }
                .buttonStyle(.borderless)
                .help("オーディオ入力デバイス一覧を更新")
            }

            if monitor.deviceOptions.isEmpty {
                Text("利用可能な入力デバイスがありません")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 2)
            } else {
                Picker("入力デバイス", selection: inputDeviceSelectionBinding) {
                    ForEach(monitor.deviceOptions) { option in
                        Text(option.label)
                            .tag(option.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private var channelRoutingRow: some View {
        HStack(alignment: .center, spacing: 8) {
            Text("チャンネル")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Picker("チャンネル", selection: channelRoutingBinding) {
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

    private var gainAndLevelSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("モニター音量")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    monitor.toggleMuted()
                } label: {
                    Image(systemName: monitor.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.caption)
                        .foregroundStyle(monitor.isMuted ? Color.orange : .secondary)
                }
                .buttonStyle(.plain)
                .help(monitor.isMuted ? "モニターミュートを解除" : "モニター出力をミュート（入力レベル計測は継続）")

                Text(monitor.isMuted ? "ミュート" : monitor.formattedGain)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(monitor.isMuted ? Color.orange : .secondary)
                    .frame(minWidth: 44, alignment: .trailing)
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

    private var bufferSizeAndLatencySection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 6) {
                Text("バッファ")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Picker("バッファサイズ", selection: bufferSizeBinding) {
                    ForEach(InputMonitorViewModel.bufferSizeOptions) { option in
                        Text(option.label)
                            .tag(option.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 176)
            }

            HStack(alignment: .center, spacing: 6) {
                Text("入力レイテンシー")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if monitor.isReconfiguring {
                    Text("再接続中…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else if let presentation = monitor.latencyPresentation {
                    LatencyBadgeView(presentation: presentation, uiState: monitor.latencyUIState)
                } else {
                    Text(monitor.inactiveBufferEstimateText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if let outputLabel = monitor.effectiveOutputDeviceLabel {
                HStack(alignment: .center, spacing: 6) {
                    Text("出力先")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Label(outputLabel, systemImage: "speaker.wave.2")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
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

    private var bufferSizeBinding: Binding<UInt32> {
        Binding(
            get: { monitor.selectedBufferSizeFrames },
            set: { monitor.selectBufferSize(frames: $0) }
        )
    }
}

/// Compact inline input level bar shown in the collapsed header while monitoring is active.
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
                    .fill(levelDisplay.isClipping ? Color.red : meterFillColor(for: peakFraction))
                    .frame(width: max(0, width * rmsFraction))

                if peakFraction > 0.02 {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(levelDisplay.isClipping ? Color.red : Color.primary.opacity(0.75))
                        .frame(width: 2)
                        .offset(x: min(max(0, width * peakFraction - 1), width - 2))
                }
            }
        }
        .frame(width: 48, height: 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("入力レベル")
        .accessibilityValue(
            InputMonitorLevelMeterMath.formatPeakDecibels(levelDisplay, isRunning: true)
        )
    }

    private func meterFillColor(for peakFraction: Double) -> Color {
        Self.meterFillColor(for: peakFraction)
    }

    internal static func meterFillColor(for peakFraction: Double) -> Color {
        if peakFraction >= InputMonitorLevelMeterMath.clipThresholdNormalized {
            return .red
        }
        if peakFraction >= InputMonitorLevelMeterMath.warningThresholdNormalized {
            return .orange
        }
        return .green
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

        HStack(spacing: 6) {
            GeometryReader { proxy in
                let width = max(proxy.size.width, 1)
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.secondary.opacity(0.18))

                    RoundedRectangle(cornerRadius: 3)
                        .fill(
                            LinearGradient(
                                colors: [.green, .green, .yellow, .orange, .red],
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
                            .fill(isClipping ? Color.red : Color.primary.opacity(0.78))
                            .frame(width: 2)
                            .offset(x: min(max(0, width * peakFraction - 1), width - 2))
                    }
                }
            }
            .frame(height: 8)

            Text(InputMonitorLevelMeterMath.formatPeakDecibels(levelDisplay, isRunning: isRunning))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(isClipping ? Color.red : .secondary)
                .frame(minWidth: 46, alignment: .trailing)

            Text("CLIP")
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(isClipping ? .white : .secondary.opacity(0.5))
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(
                    isClipping ? Color.red : Color.secondary.opacity(0.15),
                    in: RoundedRectangle(cornerRadius: 3)
                )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("入力レベル")
        .accessibilityValue(
            isClipping
                ? "クリッピング検出（\(InputMonitorLevelMeterMath.formatPeakDecibels(levelDisplay, isRunning: isRunning))）"
                : InputMonitorLevelMeterMath.formatPeakDecibels(levelDisplay, isRunning: isRunning)
        )
    }
}
