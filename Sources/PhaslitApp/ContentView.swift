import PhaslitAudio
import PhaslitDSP
import SwiftUI

struct ContentView: View {
    @Bindable var viewModel: PhaslitViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerSection
            Divider()
            if viewModel.shouldShowPermissionGuidance {
                PermissionGuidanceView(
                    detailMessage: viewModel.errorMessage,
                    onOpenSettings: { viewModel.openAudioCaptureSettings() },
                    onRetry: { viewModel.retryAfterPermissionGrant() }
                )
            }
            sourceSection
            spatialControlsSection
            if let statusNotice = viewModel.statusNotice {
                noticeBanner(message: statusNotice)
            }
            if !viewModel.shouldShowPermissionGuidance, let errorMessage = viewModel.errorMessage {
                errorBanner(
                    message: errorMessage,
                    recoverySuggestion: viewModel.errorRecoverySuggestion
                )
            }
            footerActionSection
        }
        .frame(minWidth: 420)
        .padding(16)
        .onAppear {
            viewModel.startObservingProcesses()
        }
    }

    // MARK: - Header & Status

    private var headerSection: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Phaslit")
                    .font(.title2.weight(.semibold))
                Text("ステレオ定位 抽出 / 除去")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            statusBadge
        }
    }

    private var statusBadge: some View {
        HStack(spacing: 6) {
            if viewModel.operationalStatus == .reconfiguring {
                ProgressView()
                    .controlSize(.mini)
            } else {
                Circle()
                    .fill(statusIndicatorColor)
                    .frame(width: 8, height: 8)
            }
            Text(viewModel.operationalStatus.label)
                .font(.caption.weight(.medium))
                .foregroundStyle(viewModel.operationalStatus == .stopped ? .secondary : .primary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(statusBadgeBackground, in: Capsule())
    }

    private var statusIndicatorColor: Color {
        switch viewModel.operationalStatus {
        case .stopped:
            return .secondary.opacity(0.45)
        case .active:
            return .green
        case .bypassed:
            return .orange
        case .reconfiguring:
            return .blue
        }
    }

    private var statusBadgeBackground: Color {
        switch viewModel.operationalStatus {
        case .stopped:
            return .secondary.opacity(0.14)
        case .active:
            return .green.opacity(0.16)
        case .bypassed:
            return .orange.opacity(0.18)
        case .reconfiguring:
            return .blue.opacity(0.16)
        }
    }

    // MARK: - Audio Source Selection

    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("音声ソース")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Button {
                    viewModel.refreshProcesses()
                } label: {
                    Label("一覧を更新", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
            }

            HStack(spacing: 8) {
                Picker("音声ソース", selection: sourceSelectionBinding) {
                    Text(AudioCaptureSource.systemAudio.displayName)
                        .tag(AudioCaptureSource.systemAudio)

                    if !viewModel.processes.isEmpty || viewModel.orphanedSelectedProcess != nil {
                        Divider()
                    }

                    ForEach(viewModel.processes) { process in
                        Text(processPickerLabel(for: process))
                            .tag(AudioCaptureSource.process(process))
                    }

                    if let orphaned = viewModel.orphanedSelectedProcess {
                        Text("\(orphaned.name)（リスト外）")
                            .tag(AudioCaptureSource.process(orphaned))
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity)
            }

            if viewModel.isReconfiguring {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                    Text("出力デバイスの変更に合わせて再初期化しています…")
                        .lineLimit(1)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else if let sourceName = viewModel.activeSourceName,
                let outputDeviceName = viewModel.activeOutputDeviceName
            {
                HStack(spacing: 12) {
                    Label(sourceName, systemImage: "waveform")
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Label(outputDeviceSummary(name: outputDeviceName), systemImage: "speaker.wave.2")
                        .lineLimit(1)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                Text("開始すると対象出力をミュートし、Phaslit 経由でリアルタイム処理して再生します。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func outputDeviceSummary(name: String) -> String {
        if let sampleRateText = viewModel.activeOutputSampleRateText {
            return "\(name) (\(sampleRateText))"
        }
        return name
    }

    private var sourceSelectionBinding: Binding<AudioCaptureSource> {
        Binding(
            get: { viewModel.selectedSource },
            set: { viewModel.selectSource($0) }
        )
    }

    // MARK: - Spatial DSP Controls

    private var spatialControlsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Mode")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Picker("Mode", selection: $viewModel.mode) {
                    Text("Isolate").tag(SpatialIsolationMode.isolate)
                    Text("Cut").tag(SpatialIsolationMode.cut)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 190)
            }

            SpatialFieldMeterView(
                parameters: viewModel.parameters,
                isRunning: viewModel.isRunning,
                onResetPan: { viewModel.resetPan() }
            )

            panControlRow
            widthControlRow
            depthControlRow

            Divider()

            Toggle(isOn: $viewModel.monoMonitor) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Mono Monitor")
                        .font(.subheadline.weight(.medium))
                    Text("処理後出力をモノラル合算して両耳からモニター")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
        }
        .padding(12)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }

    private var panControlRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("Pan")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text(viewModel.formattedPan)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 56, alignment: .trailing)
                Button("中央") {
                    viewModel.resetPan()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(viewModel.isPanCentered)
                .help("Pan を中央（0.00）にリセット")
            }

            Slider(
                value: $viewModel.pan,
                in: SpatialParameters.panRange
            )
        }
    }

    private var widthControlRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Width")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text(viewModel.formattedWidth)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Slider(
                value: $viewModel.width,
                in: SpatialParameters.widthRange
            )
        }
    }

    private var depthControlRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Depth")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text(viewModel.formattedDepth)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Slider(
                value: $viewModel.depth,
                in: SpatialParameters.depthRange
            )
        }
    }

    // MARK: - Notice & Error Banners

    private func noticeBanner(message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(.blue)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
            Spacer(minLength: 4)
            Button {
                viewModel.dismissStatusNotice()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("閉じる")
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.blue.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
    }

    private func errorBanner(message: String, recoverySuggestion: String?) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 3) {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                if let recoverySuggestion, !recoverySuggestion.isEmpty {
                    Text(recoverySuggestion)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            Button {
                viewModel.dismissError()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("閉じる")
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Footer Controls (Bypass & Start / Stop)

    private var footerActionSection: some View {
        HStack(spacing: 10) {
            bypassButton
            Spacer()
            Button {
                viewModel.toggleCapture()
            } label: {
                Label(
                    viewModel.isActive ? "停止" : "開始",
                    systemImage: viewModel.isActive ? "stop.fill" : "play.fill"
                )
                .frame(minWidth: 132)
            }
            .buttonStyle(.borderedProminent)
            .tint(viewModel.isActive ? .red : .accentColor)
            .controlSize(.large)
        }
    }

    @ViewBuilder
    private var bypassButton: some View {
        let label = Label(
            viewModel.bypass ? "Bypass: ON" : "Bypass",
            systemImage: viewModel.bypass
                ? "arrow.triangle.branch"
                : "slider.horizontal.3"
        )
        .frame(minWidth: 118)

        if viewModel.bypass {
            Button {
                viewModel.toggleBypass()
            } label: {
                label
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .controlSize(.large)
            .keyboardShortcut("b", modifiers: .command)
            .help("原音スルーと処理後音声を比較（⌘B）")
        } else {
            Button {
                viewModel.toggleBypass()
            } label: {
                label
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .keyboardShortcut("b", modifiers: .command)
            .help("原音スルーと処理後音声を比較（⌘B）")
        }
    }

    // MARK: - Formatting Helpers

    private func processPickerLabel(for process: AudioProcess) -> String {
        if process.isRunningOutput {
            return "\(process.name)（再生中）"
        }
        return process.name
    }
}
