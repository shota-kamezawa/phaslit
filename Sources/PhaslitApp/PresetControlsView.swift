import Observation
import PhaslitDSP
import SwiftUI

enum PresetActiveSheet: Identifiable, Equatable {
    case saveNew
    case rename(SpatialPreset)
    case manage

    var id: String {
        switch self {
        case .saveNew:
            return "save-new"
        case .rename(let preset):
            return "rename-\(preset.id)"
        case .manage:
            return "manage"
        }
    }
}

/// Observable UI state backing preset dialogs and management sheets without relying on `@State` macros.
@MainActor
@Observable
final class PresetUIState {
    var activeSheet: PresetActiveSheet?
    var presetPendingDeletion: SpatialPreset?
    var editorName: String = ""
    var editorValidationMessage: String?

    var managerRenamingPreset: SpatialPreset?
    var managerRenameText: String = ""
    var managerRenameValidationMessage: String?
    var managerDeletingPreset: SpatialPreset?

    func presentSaveNew() {
        editorName = ""
        editorValidationMessage = nil
        activeSheet = .saveNew
    }

    func presentRename(_ preset: SpatialPreset) {
        editorName = preset.name
        editorValidationMessage = nil
        activeSheet = .rename(preset)
    }

    func presentManager() {
        managerRenamingPreset = nil
        managerRenameText = ""
        managerRenameValidationMessage = nil
        managerDeletingPreset = nil
        activeSheet = .manage
    }

    func dismissActiveSheet() {
        activeSheet = nil
        editorValidationMessage = nil
    }

    func beginManagerRename(_ preset: SpatialPreset) {
        managerRenameText = preset.name
        managerRenameValidationMessage = nil
        managerRenamingPreset = preset
    }

    func dismissManagerRename() {
        managerRenamingPreset = nil
        managerRenameValidationMessage = nil
    }
}

/// Compact single-row preset selector and management controls for the main window.
struct PresetBarView: View {
    @Bindable var viewModel: PhaslitViewModel
    @Bindable var uiState: PresetUIState

    init(viewModel: PhaslitViewModel) {
        self.viewModel = viewModel
        self.uiState = viewModel.presetUIState
    }

    var body: some View {
        HStack(spacing: 8) {
            Text("プリセット")
                .font(.subheadline.weight(.medium))

            Picker("プリセット", selection: presetSelectionBinding) {
                if viewModel.selectedPresetID == nil {
                    Text("カスタム")
                        .tag(Optional<String>.none)
                    Divider()
                }

                Section("組み込み") {
                    ForEach(viewModel.builtInPresets) { preset in
                        Text(preset.name)
                            .tag(Optional(preset.id))
                    }
                }

                if !viewModel.userPresets.isEmpty {
                    Section("ユーザー") {
                        ForEach(viewModel.userPresets) { preset in
                            Text(preset.name)
                                .tag(Optional(preset.id))
                        }
                    }
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: .infinity)

            Button {
                uiState.presentSaveNew()
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("現在の設定をプリセットとして保存")

            Menu {
                if let selected = viewModel.selectedPreset, !selected.isBuiltIn {
                    Button("名前を変更…") {
                        uiState.presentRename(selected)
                    }
                    Button("削除", role: .destructive) {
                        uiState.presetPendingDeletion = selected
                    }
                    Divider()
                }

                Button("現在の設定を保存…") {
                    uiState.presentSaveNew()
                }

                Button("プリセットを管理…") {
                    uiState.presentManager()
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .imageScale(.medium)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("プリセットの編集・管理")
        }
        .sheet(item: $uiState.activeSheet) { sheet in
            switch sheet {
            case .saveNew:
                PresetNameEditorSheet(
                    title: "プリセットを保存",
                    actionLabel: "保存",
                    placeholder: "例: アコースティックギター抽出",
                    name: $uiState.editorName,
                    validationMessage: $uiState.editorValidationMessage,
                    onCancel: { uiState.dismissActiveSheet() },
                    onSubmit: { name in
                        try viewModel.saveCurrentAsPreset(name: name)
                        uiState.dismissActiveSheet()
                    }
                )
            case .rename(let preset):
                PresetNameEditorSheet(
                    title: "プリセット名を変更",
                    actionLabel: "変更",
                    placeholder: "新しいプリセット名",
                    name: $uiState.editorName,
                    validationMessage: $uiState.editorValidationMessage,
                    onCancel: { uiState.dismissActiveSheet() },
                    onSubmit: { name in
                        try viewModel.renameUserPreset(id: preset.id, to: name)
                        uiState.dismissActiveSheet()
                    }
                )
            case .manage:
                PresetManagerSheet(
                    viewModel: viewModel,
                    uiState: uiState,
                    onClose: { uiState.dismissActiveSheet() }
                )
            }
        }
        .alert(
            "プリセットを削除しますか？",
            isPresented: deletionAlertBinding,
            presenting: uiState.presetPendingDeletion
        ) { preset in
            Button("削除", role: .destructive) {
                _ = try? viewModel.deleteUserPreset(id: preset.id)
                uiState.presetPendingDeletion = nil
            }
            Button("キャンセル", role: .cancel) {
                uiState.presetPendingDeletion = nil
            }
        } message: { preset in
            Text("「\(preset.name)」を削除すると元に戻せません。")
        }
    }

    private var presetSelectionBinding: Binding<String?> {
        Binding(
            get: { viewModel.selectedPresetID },
            set: { newID in
                if let newID {
                    viewModel.applyPreset(id: newID)
                }
            }
        )
    }

    private var deletionAlertBinding: Binding<Bool> {
        Binding(
            get: { uiState.presetPendingDeletion != nil },
            set: { isPresented in
                if !isPresented {
                    uiState.presetPendingDeletion = nil
                }
            }
        )
    }
}

/// Modal prompt used for saving a new user preset or renaming an existing one.
private struct PresetNameEditorSheet: View {
    let title: String
    let actionLabel: String
    let placeholder: String
    @Binding var name: String
    @Binding var validationMessage: String?
    let onCancel: () -> Void
    let onSubmit: (String) throws -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.headline)

            TextField(placeholder, text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    commit()
                }
                .onChange(of: name) { _, _ in
                    if validationMessage != nil {
                        validationMessage = nil
                    }
                }

            if let validationMessage {
                Text(validationMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("キャンセル") {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)

                Button(actionLabel) {
                    commit()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(SpatialPreset.sanitizeName(name).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 320)
    }

    private func commit() {
        do {
            try onSubmit(name)
        } catch {
            validationMessage = error.localizedDescription
        }
    }
}

/// Management sheet listing user presets (apply / rename / delete) and built-in presets.
private struct PresetManagerSheet: View {
    @Bindable var viewModel: PhaslitViewModel
    @Bindable var uiState: PresetUIState
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("プリセット管理")
                    .font(.headline)
                Spacer()
                Button("閉じる") {
                    onClose()
                }
                .keyboardShortcut(.cancelAction)
            }

            List {
                Section("ユーザープリセット") {
                    if viewModel.userPresets.isEmpty {
                        Text("保存済みのユーザープリセットはありません。メイン画面の「＋」から現在の設定を保存できます。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(viewModel.userPresets) { preset in
                            userPresetRow(preset)
                        }
                    }
                }

                Section("組み込みプリセット") {
                    ForEach(viewModel.builtInPresets) { preset in
                        builtInPresetRow(preset)
                    }
                }
            }
            .listStyle(.inset)
        }
        .padding(16)
        .frame(width: 400, height: 360)
        .sheet(item: $uiState.managerRenamingPreset) { preset in
            PresetNameEditorSheet(
                title: "プリセット名を変更",
                actionLabel: "変更",
                placeholder: "新しいプリセット名",
                name: $uiState.managerRenameText,
                validationMessage: $uiState.managerRenameValidationMessage,
                onCancel: { uiState.dismissManagerRename() },
                onSubmit: { newName in
                    try viewModel.renameUserPreset(id: preset.id, to: newName)
                    uiState.dismissManagerRename()
                }
            )
        }
        .alert(
            "プリセットを削除しますか？",
            isPresented: deletionAlertBinding,
            presenting: uiState.managerDeletingPreset
        ) { preset in
            Button("削除", role: .destructive) {
                _ = try? viewModel.deleteUserPreset(id: preset.id)
                uiState.managerDeletingPreset = nil
            }
            Button("キャンセル", role: .cancel) {
                uiState.managerDeletingPreset = nil
            }
        } message: { preset in
            Text("「\(preset.name)」を削除すると元に戻せません。")
        }
    }

    private func userPresetRow(_ preset: SpatialPreset) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(preset.name)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    if viewModel.selectedPresetID == preset.id {
                        Text("適用中")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
                Text(Self.summaryText(for: preset.parameters))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button("適用") {
                viewModel.applyPreset(id: preset.id)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)

            Button {
                uiState.beginManagerRename(preset)
            } label: {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .help("名前を変更")

            Button(role: .destructive) {
                uiState.managerDeletingPreset = preset
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("削除")
        }
        .padding(.vertical, 2)
    }

    private func builtInPresetRow(_ preset: SpatialPreset) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(preset.name)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    if viewModel.selectedPresetID == preset.id {
                        Text("適用中")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
                Text(Self.summaryText(for: preset.parameters))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button("適用") {
                viewModel.applyPreset(id: preset.id)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(.vertical, 2)
    }

    private var deletionAlertBinding: Binding<Bool> {
        Binding(
            get: { uiState.managerDeletingPreset != nil },
            set: { isPresented in
                if !isPresented {
                    uiState.managerDeletingPreset = nil
                }
            }
        )
    }

    private static func summaryText(for parameters: SpatialParameters) -> String {
        let modeText = parameters.mode == .isolate ? "Isolate" : "Cut"
        var parts: [String] = [
            modeText,
            "Pan \(PhaslitViewModel.formatPan(parameters.pan))",
            "W \(PhaslitViewModel.formatWidth(parameters.width))",
            "D \(PhaslitViewModel.formatDepth(parameters.depth))",
        ]
        if parameters.hpfEnabled {
            parts.append("HPF \(PhaslitViewModel.formatFrequency(parameters.hpfFrequencyHz))")
        }
        if parameters.lpfEnabled {
            parts.append("LPF \(PhaslitViewModel.formatFrequency(parameters.lpfFrequencyHz))")
        }
        return parts.joined(separator: " / ")
    }
}
