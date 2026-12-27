import PhaslitApplication
import SwiftUI

/// Menu bar icon label reflecting capture and bypass state via SF Symbols.
struct MenuBarStatusLabelView: View {
    let viewModel: PhaslitViewModel

    var body: some View {
        let presentation = viewModel.menuBarIconPresentation
        Label(presentation.accessibilityLabel, systemImage: presentation.systemImageName)
    }
}

/// Native macOS menu bar quick-action menu for resident background operation.
struct MenuBarMenuContentView: View {
    @Bindable var viewModel: PhaslitViewModel
    let onOpenMainWindow: (@escaping @MainActor () -> Void) -> Void
    let onOpenSettings: (@escaping @MainActor () -> Void) -> Void
    let onQuit: @MainActor () -> Void

    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        statusSection
        Divider()
        captureControlSection
        Divider()
        inputMonitorSection
        Divider()
        residencySettingsSection
        Divider()
        windowAndQuitSection
    }

    // MARK: - Sections

    @ViewBuilder
    private var statusSection: some View {
        Text("Phaslit — \(viewModel.menuBarIconPresentation.statusSummary)")
        Text("ソース: \(viewModel.menuBarSourceSummary)")

        if let outputDeviceName = viewModel.activeOutputDeviceName {
            if let sampleRateText = viewModel.activeOutputSampleRateText {
                Text("出力: \(outputDeviceName) (\(sampleRateText))")
            } else {
                Text("出力: \(outputDeviceName)")
            }
        }

        if let compactLatency = viewModel.compactLatencyText {
            Text("遅延: \(compactLatency)")
        }

        if viewModel.shouldShowPermissionGuidance {
            Text("音声キャプチャ権限が必要です")
        } else if let errorMessage = viewModel.errorMessage {
            Text("エラー: \(errorMessage)")
        }
    }

    @ViewBuilder
    private var captureControlSection: some View {
        switch viewModel.inputMode {
        case .liveCapture:
            Button {
                viewModel.toggleCapture()
            } label: {
                Label(
                    viewModel.isActive ? "停止" : "開始",
                    systemImage: viewModel.isActive ? "stop.fill" : "play.fill"
                )
            }
        case .filePlayback:
            Button {
                viewModel.toggleFilePlayback()
            } label: {
                Label(
                    viewModel.isFilePlaying ? "一時停止" : "再生",
                    systemImage: viewModel.isFilePlaying ? "pause.fill" : "play.fill"
                )
            }
            .disabled(!viewModel.hasLoadedAudioFile)

            Button {
                viewModel.returnToStart()
            } label: {
                Label("先頭へ戻る", systemImage: "backward.end.fill")
            }
            .disabled(!viewModel.hasLoadedAudioFile)
        }

        Toggle(isOn: $viewModel.bypass) {
            Label(
                viewModel.bypass ? "Bypass: ON" : "Bypass",
                systemImage: viewModel.bypass ? "arrow.triangle.branch" : "slider.horizontal.3"
            )
        }

        Menu("プリセット: \(viewModel.menuBarPresetLabel)") {
            Section("組み込み") {
                ForEach(viewModel.builtInPresets) { preset in
                    Toggle(isOn: presetToggleBinding(for: preset)) {
                        Text(preset.name)
                    }
                }
            }

            if !viewModel.userPresets.isEmpty {
                Divider()
                Section("ユーザー") {
                    ForEach(viewModel.userPresets) { preset in
                        Toggle(isOn: presetToggleBinding(for: preset)) {
                            Text(preset.name)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var inputMonitorSection: some View {
        Toggle(isOn: inputMonitorToggleBinding) {
            Label(
                viewModel.inputMonitor.menuBarToggleLabel,
                systemImage: viewModel.inputMonitor.isActive ? "mic.fill" : "mic"
            )
        }
        .disabled(viewModel.inputMonitor.isRequestingPermission)

        if let detail = viewModel.inputMonitor.menuBarStatusDetail {
            Text(detail)
        }

        if viewModel.inputMonitor.shouldShowPermissionGuidance {
            Button {
                viewModel.inputMonitor.openMicrophoneSettings()
            } label: {
                Label("マイク権限のシステム設定を開く", systemImage: "gearshape")
            }
        }
    }

    @ViewBuilder
    private var residencySettingsSection: some View {
        Toggle("メニューバーに常駐", isOn: $viewModel.isMenuBarResidentEnabled)
        Toggle("閉じたとき Dock を隠す", isOn: $viewModel.hideDockIconWhenWindowClosed)
            .disabled(!viewModel.isMenuBarResidentEnabled)
    }

    @ViewBuilder
    private var windowAndQuitSection: some View {
        Button {
            onOpenMainWindow {
                openWindow(id: PhaslitApp.mainWindowID)
            }
        } label: {
            Label("メインウィンドウを開く", systemImage: "macwindow")
        }

        Button {
            onOpenSettings {
                openSettings()
            }
        } label: {
            Label("設定…", systemImage: "gearshape")
        }
        .keyboardShortcut(",", modifiers: .command)

        Divider()

        Button {
            onQuit()
        } label: {
            Label("Phaslit を終了", systemImage: "power")
        }
        .keyboardShortcut("q")
    }

    private var inputMonitorToggleBinding: Binding<Bool> {
        Binding(
            get: { viewModel.inputMonitor.isMonitoringToggleOn },
            set: { viewModel.inputMonitor.setMonitoringEnabled($0) }
        )
    }

    private func presetToggleBinding(for preset: SpatialPreset) -> Binding<Bool> {
        Binding(
            get: { viewModel.selectedPresetID == preset.id },
            set: { _ in
                viewModel.applyPreset(id: preset.id)
            }
        )
    }
}
