import PhaslitApplication
import PhaslitDSP
import SwiftUI

/// Tab identifier for the macOS standard `Settings` scene (`⌘,`).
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

    init(selectedTab: SettingsTab = .general) {
        self.selectedTab = selectedTab
    }
}

/// Standard macOS `Settings` window hosting low-frequency residency and audio preferences
/// separated from the main window per `docs/design.md` Section 2.2.
struct SettingsView: View {
    @Bindable var viewModel: PhaslitViewModel
    @Bindable var uiState: SettingsUIState

    init(viewModel: PhaslitViewModel, uiState: SettingsUIState = SettingsUIState()) {
        self.viewModel = viewModel
        self.uiState = uiState
    }

    var body: some View {
        TabView(selection: $uiState.selectedTab) {
            SettingsGeneralTabView(viewModel: viewModel)
                .tabItem {
                    Label(SettingsTab.general.label, systemImage: SettingsTab.general.systemImage)
                }
                .tag(SettingsTab.general)

            SettingsAudioTabView(viewModel: viewModel)
                .tabItem {
                    Label(SettingsTab.audio.label, systemImage: SettingsTab.audio.systemImage)
                }
                .tag(SettingsTab.audio)
        }
        .frame(minWidth: 520, idealWidth: 520, minHeight: 300)
        .background(DesignTokens.Surface.window)
    }
}

/// General settings tab controlling menu bar residency and Dock icon visibility.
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
                            Text("メインウィンドウを閉じても音声処理とメニューバー操作を継続します。")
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

            Spacer(minLength: 0)
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Audio settings tab controlling STFT FFT size, shared output audio device, and input monitor buffer size.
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

            Spacer(minLength: 0)
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var fftPresetSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
                Text("FFT サイズ")
                    .font(DesignTokens.Typography.parameterLabel)
                Spacer(minLength: DesignTokens.Spacing.sm)
                Picker("FFT サイズ", selection: $viewModel.selectedFFTPreset) {
                    ForEach(DSPFFTPreset.allCases, id: \.self) { preset in
                        Text(PhaslitViewModel.formatFFTPresetLabel(preset))
                            .tag(preset)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 220)
            }

            Text(fftLatencyComparisonText)
                .font(DesignTokens.Typography.numericCaption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .help(viewModel.fftPresetHelpText)
    }

    private var outputDeviceSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
                Text("出力先")
                    .font(DesignTokens.Typography.parameterLabel)
                    .fixedSize(horizontal: true, vertical: false)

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
                .frame(maxWidth: .infinity)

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
        }
    }

    private var inputMonitorBufferSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
                Text("入力モニターバッファ")
                    .font(DesignTokens.Typography.parameterLabel)
                Spacer(minLength: DesignTokens.Spacing.sm)
                Picker("入力モニターバッファ", selection: inputMonitorBufferSizeBinding) {
                    ForEach(InputMonitorViewModel.bufferSizeOptions) { option in
                        Text(option.label)
                            .tag(option.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 220)
            }

            Text("低遅延パス推定遅延: \(viewModel.inputMonitor.inactiveBufferEstimateText)")
                .font(DesignTokens.Typography.numericCaption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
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
