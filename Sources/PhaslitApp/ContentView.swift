import PhaslitAudio
import SwiftUI

struct ContentView: View {
    let viewModel: PassthroughViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerSection
            Divider()
            sourceSection
            statusSection
            if let errorMessage = viewModel.errorMessage {
                errorBanner(message: errorMessage)
            }
            controlSection
        }
        .frame(minWidth: 420, minHeight: 360)
        .padding(16)
        .onAppear {
            viewModel.startObservingProcesses()
        }
    }

    private var headerSection: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Phaslit")
                    .font(.title2.weight(.semibold))
                Text("Core Audio Process Tap パススルー")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 6) {
                Circle()
                    .fill(viewModel.isRunning ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 8, height: 8)
                Text(viewModel.isRunning ? "パススルー実行中" : "停止中")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(viewModel.isRunning ? .primary : .secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(.quaternary.opacity(0.6), in: Capsule())
        }
    }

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

            List {
                sourceRow(
                    title: AudioCaptureSource.systemAudio.displayName,
                    subtitle: "すべての再生アプリ（自プロセス除外）",
                    isActiveAudio: false,
                    isSelected: viewModel.selectedSource == .systemAudio
                ) {
                    viewModel.selectSource(.systemAudio)
                }

                if viewModel.processes.isEmpty {
                    Text("オーディオ出力中のアプリが検出されませんでした")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                } else {
                    ForEach(viewModel.processes) { process in
                        let source = AudioCaptureSource.process(process)
                        sourceRow(
                            title: process.name,
                            subtitle: processSubtitle(for: process),
                            isActiveAudio: process.isRunningOutput,
                            isSelected: viewModel.selectedSource == source
                        ) {
                            viewModel.selectSource(source)
                        }
                    }
                }
            }
            .listStyle(.bordered)
            .frame(minHeight: 150)
        }
    }

    private func sourceRow(
        title: String,
        subtitle: String,
        isActiveAudio: Bool,
        isSelected: Bool,
        onSelect: @escaping () -> Void
    ) -> some View {
        Button(action: onSelect) {
            HStack(spacing: 8) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.body)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if isActiveAudio {
                    Text("再生中")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.15), in: Capsule())
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var statusSection: some View {
        Group {
            if let sourceName = viewModel.activeSourceName,
                let outputDeviceName = viewModel.activeOutputDeviceName
            {
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("対象ソース", value: sourceName)
                    LabeledContent("出力デバイス", value: outputDeviceName)
                }
                .font(.caption)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            } else {
                Text("開始すると対象アプリの元出力をミュートし、Phaslit 経由で無加工パススルー再生します。停止または終了すると元の出力が復元されます。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func errorBanner(message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }

    private var controlSection: some View {
        HStack {
            Spacer()
            Button {
                viewModel.toggleCapture()
            } label: {
                Label(
                    viewModel.isRunning ? "パススルー停止" : "パススルー開始",
                    systemImage: viewModel.isRunning ? "stop.fill" : "play.fill"
                )
                .frame(minWidth: 160)
            }
            .buttonStyle(.borderedProminent)
            .tint(viewModel.isRunning ? .red : .accentColor)
            .controlSize(.large)
            Spacer()
        }
    }

    private func processSubtitle(for process: AudioProcess) -> String {
        if let bundleID = process.bundleID {
            return "\(bundleID) (PID \(process.pid))"
        }
        return "PID \(process.pid)"
    }
}
