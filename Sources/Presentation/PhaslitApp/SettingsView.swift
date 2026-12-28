import PhaslitApplication
import PhaslitDSP
import SwiftUI

/// Layout metrics for the resizable two-pane macOS `Settings` window.
enum SettingsLayoutMetrics {
    static let defaultWidth: CGFloat = 560
    static let defaultHeight: CGFloat = 360
    static let minWidth: CGFloat = 460
    static let minHeight: CGFloat = 280
    static let sidebarWidth: CGFloat = 152
    static let detailContentMaxWidth: CGFloat = 560
    static let defaultSize = CGSize(width: defaultWidth, height: defaultHeight)
    static let minSize = CGSize(width: minWidth, height: minHeight)
}

/// Category identifier for the two-pane macOS `Settings` scene (`⌘,`).
enum SettingsTab: String, CaseIterable, Hashable, Sendable {
    case general
    case audio

    var label: String {
        switch self {
        case .general:
            return "一般"
        case .audio:
            return "オーディオ"
        }
    }

    var systemImage: String {
        switch self {
        case .general:
            return "gearshape"
        case .audio:
            return "waveform"
        }
    }
}

/// Observable UI state for `SettingsView` without relying on `@State` macros.
@MainActor
@Observable
final class SettingsUIState {
    var selectedTab: SettingsTab
    var hoveredTab: SettingsTab?

    init(selectedTab: SettingsTab = .general, hoveredTab: SettingsTab? = nil) {
        self.selectedTab = selectedTab
        self.hoveredTab = hoveredTab
    }
}

/// Resizable two-pane macOS `Settings` window hosting low-frequency residency and audio
/// preferences separated from the main window per `docs/design.md` Section 2.2.
struct SettingsView: View {
    @Bindable var viewModel: PhaslitViewModel
    @Bindable var uiState: SettingsUIState

    init(viewModel: PhaslitViewModel, uiState: SettingsUIState = SettingsUIState()) {
        self.viewModel = viewModel
        self.uiState = uiState
    }

    var body: some View {
        HStack(spacing: 0) {
            SettingsSidebarView(uiState: uiState)

            Divider()

            ScrollView(.vertical) {
                detailContent
                    .frame(maxWidth: SettingsLayoutMetrics.detailContentMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(DesignTokens.Surface.window)
        }
        .frame(
            minWidth: SettingsLayoutMetrics.minWidth,
            idealWidth: SettingsLayoutMetrics.defaultWidth,
            maxWidth: .infinity,
            minHeight: SettingsLayoutMetrics.minHeight,
            idealHeight: SettingsLayoutMetrics.defaultHeight,
            maxHeight: .infinity
        )
        .background(DesignTokens.Surface.window)
    }

    @ViewBuilder
    private var detailContent: some View {
        switch uiState.selectedTab {
        case .general:
            SettingsGeneralTabView(viewModel: viewModel)
        case .audio:
            SettingsAudioTabView(viewModel: viewModel)
        }
    }
}

/// Leading navigation sidebar listing Settings categories in a compact two-pane layout.
private struct SettingsSidebarView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var uiState: SettingsUIState

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
            ForEach(SettingsTab.allCases, id: \.self) { tab in
                sidebarRow(for: tab)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .padding(.vertical, DesignTokens.Spacing.md)
        .frame(width: SettingsLayoutMetrics.sidebarWidth, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(sidebarSurfaceOverlay)
        .background(DesignTokens.Surface.window)
    }

    private var sidebarSurfaceOverlay: Color {
        switch colorScheme {
        case .dark:
            return Color.white.opacity(0.08)
        case .light:
            return Color(nsColor: .controlBackgroundColor)
        @unknown default:
            return Color(nsColor: .controlBackgroundColor)
        }
    }

    private func sidebarRow(for tab: SettingsTab) -> some View {
        let isSelected = uiState.selectedTab == tab
        let isHovered = uiState.hoveredTab == tab

        return Button {
            uiState.selectedTab = tab
        } label: {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: tab.systemImage)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary.opacity(0.75))
                    .frame(width: 18, height: 18, alignment: .center)

                Text(tab.label)
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.88))
                    .lineLimit(1)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, DesignTokens.Spacing.sm)
            .padding(.vertical, DesignTokens.Spacing.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.control))
            .background(
                rowBackground(isSelected: isSelected, isHovered: isHovered),
                in: RoundedRectangle(cornerRadius: DesignTokens.Radius.control)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                uiState.hoveredTab = tab
            } else if uiState.hoveredTab == tab {
                uiState.hoveredTab = nil
            }
        }
        .accessibilityLabel(tab.label)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private func rowBackground(isSelected: Bool, isHovered: Bool) -> Color {
        if isSelected {
            return Color.accentColor.opacity(colorScheme == .dark ? 0.30 : 0.16)
        }
        if isHovered {
            return Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06)
        }
        return .clear
    }
}

/// General settings pane controlling menu bar residency and Dock icon visibility.
struct SettingsGeneralTabView: View {
    @Bindable var viewModel: PhaslitViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            SectionHeader("一般", subtitle: "メニューバー常駐と Dock 表示")

            SurfaceCard {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                    HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("メニューバーに常駐")
                                .font(DesignTokens.Typography.parameterLabel)
                            Text("ウィンドウを閉じても音声処理とメニューバー操作を継続します。")
                                .font(DesignTokens.Typography.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: DesignTokens.Spacing.sm)
                        Toggle("メニューバーに常駐", isOn: $viewModel.isMenuBarResidentEnabled)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .help("メインウィンドウを閉じてもキャプチャとアプリ動作を継続します")
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                        Toggle("閉じたとき Dock を隠す", isOn: $viewModel.hideDockIconWhenWindowClosed)
                            .toggleStyle(.checkbox)
                            .controlSize(.small)
                            .font(DesignTokens.Typography.parameterLabel)
                            .foregroundStyle(viewModel.isMenuBarResidentEnabled ? .primary : .secondary)
                            .disabled(!viewModel.isMenuBarResidentEnabled)
                            .help("常駐モードでメインウィンドウを閉じている間、Dock アイコンを非表示にします")

                        Text("メニューバー常駐が有効なときのみ変更できます。Dock 非表示中でもメニューバーからメインウィンドウと設定を開けます。")
                            .font(DesignTokens.Typography.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 18)
                    }
                }
            }
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

/// Audio settings pane controlling STFT FFT size, shared output audio device, and input monitor buffer size.
struct SettingsAudioTabView: View {
    @Bindable var viewModel: PhaslitViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            SectionHeader("オーディオ", subtitle: "FFT サイズ・出力先・入力モニターバッファ")

            SurfaceCard {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                    fftPresetSection
                    Divider()
                    outputDeviceSection
                    Divider()
                    inputMonitorBufferSection
                }
            }
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var fftPresetSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
                    Text("FFT サイズ")
                        .font(DesignTokens.Typography.parameterLabel)
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: DesignTokens.Spacing.sm)
                    fftPresetPicker
                        .frame(width: 204)
                }

                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    Text("FFT サイズ")
                        .font(DesignTokens.Typography.parameterLabel)
                    fftPresetPicker
                        .frame(maxWidth: .infinity)
                }
            }

            Text(fftLatencyComparisonText)
                .font(DesignTokens.Typography.numericCaption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .help(viewModel.fftPresetHelpText)
    }

    private var fftPresetPicker: some View {
        Picker("FFT サイズ", selection: $viewModel.selectedFFTPreset) {
            ForEach(DSPFFTPreset.allCases, id: \.self) { preset in
                Text(PhaslitViewModel.formatFFTPresetLabel(preset))
                    .tag(preset)
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .controlSize(.small)
    }

    private var outputDeviceSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
                Text("出力先")
                    .font(DesignTokens.Typography.parameterLabel)
                    .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: DesignTokens.Spacing.sm)

                Picker("出力先", selection: outputDeviceSelectionBinding) {
                    Text(viewModel.systemDefaultOutputDeviceOption.label)
                        .tag(viewModel.systemDefaultOutputDeviceOption.id)

                    if !viewModel.outputDeviceOptions.isEmpty || viewModel.orphanedOutputDeviceOption != nil {
                        Divider()
                    }

                    ForEach(viewModel.outputDeviceOptions) { option in
                        Text(option.label)
                            .tag(option.id)
                    }

                    if let orphaned = viewModel.orphanedOutputDeviceOption {
                        Text(orphaned.label)
                            .tag(orphaned.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .trailing)

                Button {
                    viewModel.refreshOutputDevices()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(DesignTokens.Typography.caption)
                }
                .buttonStyle(.borderless)
                .help("出力オーディオデバイス一覧を更新")
                .accessibilityLabel("出力オーディオデバイス一覧を更新")
            }

            Text("メインウィンドウ下部の出力先クイック選択と双方向同期します。")
                .font(DesignTokens.Typography.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var inputMonitorBufferSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
                    Text("入力モニターバッファ")
                        .font(DesignTokens.Typography.parameterLabel)
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: DesignTokens.Spacing.sm)
                    inputMonitorBufferPicker
                        .frame(width: 184)
                }

                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    Text("入力モニターバッファ")
                        .font(DesignTokens.Typography.parameterLabel)
                    inputMonitorBufferPicker
                        .frame(maxWidth: .infinity)
                }
            }

            Text("低遅延パス推定遅延: \(viewModel.inputMonitor.inactiveBufferEstimateText)")
                .font(DesignTokens.Typography.numericCaption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var inputMonitorBufferPicker: some View {
        Picker("入力モニターバッファ", selection: inputMonitorBufferSizeBinding) {
            ForEach(InputMonitorViewModel.bufferSizeOptions) { option in
                Text(option.label)
                    .tag(option.id)
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .controlSize(.small)
    }

    private var fftLatencyComparisonText: String {
        let rawRate =
            viewModel.effectiveOutputDevice?.sampleRate
            ?? viewModel.loadedAudioFile?.sampleRate
            ?? StereoSTFTPipeline.defaultSampleRate
        let resolvedRate = rawRate > 0 ? rawRate : StereoSTFTPipeline.defaultSampleRate
        let rateLabel = PhaslitViewModel.formatSampleRate(resolvedRate)
        let standardMs = PhaslitViewModel.formatLatencyMilliseconds(
            DSPFFTPreset.standard.latencySeconds(at: resolvedRate)
        )
        let lowLatencyMs = PhaslitViewModel.formatLatencyMilliseconds(
            DSPFFTPreset.lowLatency.latencySeconds(at: resolvedRate)
        )
        return "\(rateLabel) 時の DSP 遅延: 標準 (2048) = \(standardMs) / 低遅延 (1024) = \(lowLatencyMs)"
    }

    private var outputDeviceSelectionBinding: Binding<String> {
        Binding(
            get: { viewModel.selectedOutputDeviceOptionID },
            set: { viewModel.selectOutputDevice(optionID: $0) }
        )
    }

    private var inputMonitorBufferSizeBinding: Binding<UInt32> {
        Binding(
            get: { viewModel.inputMonitor.selectedBufferSizeFrames },
            set: { viewModel.inputMonitor.selectBufferSize(frames: $0) }
        )
    }
}
