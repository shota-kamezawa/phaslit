import Observation
import PhaslitApplication
import PhaslitDSP
import PhaslitLocalization
import SwiftUI

/// Compact single-row preset selector and management controls for the main window.
struct PresetBarView: View {
    @Bindable var viewModel: PhaslitViewModel
    @Bindable var uiState: PresetUIState

    init(viewModel: PhaslitViewModel) {
        self.viewModel = viewModel
        self.uiState = viewModel.presetUIState
    }

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Text(PhaslitL10n.string("preset.title"))
                .font(DesignTokens.Typography.parameterLabel)

            Picker(PhaslitL10n.string("preset.title"), selection: presetSelectionBinding) {
                if viewModel.selectedPresetID == nil {
                    Text(PhaslitL10n.string("preset.custom"))
                        .tag(Optional<String>.none)
                    Divider()
                }

                Section(PhaslitL10n.string("preset.section.builtIn")) {
                    ForEach(viewModel.builtInPresets) { preset in
                        Text(preset.name)
                            .tag(Optional(preset.id))
                    }
                }

                if !viewModel.userPresets.isEmpty {
                    Section(PhaslitL10n.string("preset.section.user")) {
                        ForEach(viewModel.userPresets) { preset in
                            Text(preset.name)
                                .tag(Optional(preset.id))
                        }
                    }
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(PhaslitL10n.string("preset.picker.help"))

            Button {
                uiState.presentSaveNew()
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(PhaslitL10n.string("preset.saveNew.help"))

            Menu {
                if let selected = viewModel.selectedPreset, !selected.isBuiltIn {
                    Button(PhaslitL10n.string("preset.menu.rename")) {
                        uiState.presentRename(selected)
                    }
                    Button(PhaslitL10n.string("common.delete"), role: .destructive) {
                        uiState.presetPendingDeletion = selected
                    }
                    Divider()
                }

                Button(PhaslitL10n.string("preset.menu.saveCurrent")) {
                    uiState.presentSaveNew()
                }

                Button(PhaslitL10n.string("preset.menu.manage")) {
                    uiState.presentManager()
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .imageScale(.medium)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(PhaslitL10n.string("preset.menu.help"))
        }
        .sheet(item: $uiState.activeSheet) { sheet in
            switch sheet {
            case .saveNew:
                PresetNameEditorSheet(
                    title: PhaslitL10n.string("preset.sheet.saveTitle"),
                    actionLabel: PhaslitL10n.string("common.save"),
                    placeholder: PhaslitL10n.string("preset.sheet.savePlaceholder"),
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
                    title: PhaslitL10n.string("preset.sheet.renameTitle"),
                    actionLabel: PhaslitL10n.string("preset.sheet.renameAction"),
                    placeholder: PhaslitL10n.string("preset.sheet.renamePlaceholder"),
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
            PhaslitL10n.string("preset.deleteAlert.title"),
            isPresented: deletionAlertBinding,
            presenting: uiState.presetPendingDeletion
        ) { preset in
            Button(PhaslitL10n.string("common.delete"), role: .destructive) {
                _ = try? viewModel.deleteUserPreset(id: preset.id)
                uiState.presetPendingDeletion = nil
            }
            Button(PhaslitL10n.string("common.cancel"), role: .cancel) {
                uiState.presetPendingDeletion = nil
            }
        } message: { preset in
            Text(PhaslitL10n.format("preset.deleteAlert.message", preset.name))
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
                Button(PhaslitL10n.string("common.cancel")) {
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
internal struct PresetManagerSheet: View {
    @Bindable var viewModel: PhaslitViewModel
    @Bindable var uiState: PresetUIState
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(PhaslitL10n.string("preset.manager.title"))
                    .font(.headline)
                Spacer()
                Button(PhaslitL10n.string("common.close")) {
                    onClose()
                }
                .keyboardShortcut(.cancelAction)
            }

            List {
                Section(PhaslitL10n.string("preset.manager.userSection")) {
                    if viewModel.userPresets.isEmpty {
                        Text(PhaslitL10n.string("preset.manager.emptyUser"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(viewModel.userPresets) { preset in
                            userPresetRow(preset)
                        }
                    }
                }

                Section(PhaslitL10n.string("preset.manager.builtInSection")) {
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
                title: PhaslitL10n.string("preset.sheet.renameTitle"),
                actionLabel: PhaslitL10n.string("preset.sheet.renameAction"),
                placeholder: PhaslitL10n.string("preset.sheet.renamePlaceholder"),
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
            PhaslitL10n.string("preset.deleteAlert.title"),
            isPresented: deletionAlertBinding,
            presenting: uiState.managerDeletingPreset
        ) { preset in
            Button(PhaslitL10n.string("common.delete"), role: .destructive) {
                _ = try? viewModel.deleteUserPreset(id: preset.id)
                uiState.managerDeletingPreset = nil
            }
            Button(PhaslitL10n.string("common.cancel"), role: .cancel) {
                uiState.managerDeletingPreset = nil
            }
        } message: { preset in
            Text(PhaslitL10n.format("preset.deleteAlert.message", preset.name))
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
                        Text(PhaslitL10n.string("preset.manager.active"))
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
            Button(PhaslitL10n.string("preset.manager.apply")) {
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
            .help(PhaslitL10n.string("preset.manager.rename.help"))

            Button(role: .destructive) {
                uiState.managerDeletingPreset = preset
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help(PhaslitL10n.string("common.delete"))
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
                        Text(PhaslitL10n.string("preset.manager.active"))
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
            Button(PhaslitL10n.string("preset.manager.apply")) {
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

    internal static func summaryText(for parameters: SpatialParameters) -> String {
        let modeText = PhaslitL10n.string(parameters.mode == .isolate ? "spatial.mode.isolate" : "spatial.mode.cut")
        var parts: [String]
        switch parameters.axis {
        case .space:
            parts = [
                modeText,
                "\(PhaslitL10n.string("spatial.position.pan")) \(PhaslitViewModel.formatPan(parameters.pan))",
            ]
        case .motion:
            parts = [
                PhaslitL10n.string("spatial.axis.motion"),
                modeText,
                PhaslitViewModel.formatPosition(parameters.pan, axis: .motion),
            ]
        }
        parts.append("\(PhaslitL10n.string("spatial.width.title")) \(PhaslitViewModel.formatWidth(parameters.width))")
        parts.append("\(PhaslitL10n.string("spatial.depth.title")) \(PhaslitViewModel.formatDepth(parameters.depth))")
        if abs(parameters.makeupGainDb - SpatialParameters.defaultMakeupGainDb)
            >= PhaslitFormatting.makeupGainDefaultTolerance
        {
            parts.append(
                "\(PhaslitL10n.string("spatial.gain.title")) \(PhaslitViewModel.formatMakeupGain(parameters.makeupGainDb))"
            )
        }
        if parameters.hpfEnabled {
            parts.append(
                "\(PhaslitL10n.string("filter.hpf.short")) \(PhaslitViewModel.formatFrequency(parameters.hpfFrequencyHz))"
            )
        }
        if parameters.lpfEnabled {
            parts.append(
                "\(PhaslitL10n.string("filter.lpf.short")) \(PhaslitViewModel.formatFrequency(parameters.lpfFrequencyHz))"
            )
        }
        return parts.joined(separator: " / ")
    }
}
