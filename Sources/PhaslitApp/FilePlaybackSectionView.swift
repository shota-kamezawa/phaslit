import Observation
import PhaslitAudio
import SwiftUI
import UniformTypeIdentifiers

/// Observable UI state for the file playback section without relying on `@State` macros.
@MainActor
@Observable
final class FilePlaybackUIState {
    var isImporterPresented = false
    var isDropTargeted = false
}

/// File playback input section: loaded file info, file picker, and seek bar.
struct FilePlaybackSectionView: View {
    @Bindable var viewModel: PhaslitViewModel
    @Bindable var uiState: FilePlaybackUIState

    init(viewModel: PhaslitViewModel) {
        self.viewModel = viewModel
        self.uiState = viewModel.filePlaybackUIState
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                fileInfo
                Spacer(minLength: 8)
                Button {
                    uiState.isImporterPresented = true
                } label: {
                    Label("ファイルを選択…", systemImage: "folder")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            seekRow

            if let outputDeviceName = viewModel.activeOutputDeviceName {
                Label(outputDeviceSummary(name: outputDeviceName), systemImage: "speaker.wave.2")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                .opacity(uiState.isDropTargeted ? 1 : 0)
        }
        .fileImporter(
            isPresented: $uiState.isImporterPresented,
            allowedContentTypes: [.audio],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                viewModel.loadAudioFile(at: url)
            }
        }
    }

    // MARK: - File Info

    @ViewBuilder
    private var fileInfo: some View {
        if let file = viewModel.loadedAudioFile {
            VStack(alignment: .leading, spacing: 2) {
                Label(file.fileName, systemImage: "music.note")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(PhaslitViewModel.formatFileSummary(file))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Text("音声ファイルをドロップ、または選択")
                    .font(.subheadline.weight(.medium))
                Text("WAV / MP3 / M4A / AIFF / FLAC 等")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Seek Bar

    private var seekRow: some View {
        HStack(spacing: 8) {
            Text(PhaslitViewModel.formatPlaybackTime(viewModel.playbackCurrentTime))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 40, alignment: .trailing)

            Slider(
                value: seekBinding,
                in: 0...max(viewModel.playbackDuration, 0.001),
                onEditingChanged: { isEditing in
                    if isEditing {
                        viewModel.beginSeeking()
                    } else {
                        viewModel.endSeeking(at: viewModel.playbackCurrentTime)
                    }
                }
            )
            .controlSize(.small)
            .disabled(viewModel.loadedAudioFile == nil)

            Text(PhaslitViewModel.formatPlaybackTime(viewModel.playbackDuration))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 40, alignment: .leading)
        }
    }

    private var seekBinding: Binding<Double> {
        Binding(
            get: { min(viewModel.playbackCurrentTime, max(viewModel.playbackDuration, 0.001)) },
            set: { newValue in
                if viewModel.isSeeking {
                    viewModel.updateSeekingPreview(newValue)
                } else {
                    viewModel.seekFile(to: newValue)
                }
            }
        )
    }

    private func outputDeviceSummary(name: String) -> String {
        if let sampleRateText = viewModel.activeOutputSampleRateText {
            return "\(name) (\(sampleRateText))"
        }
        return name
    }
}
