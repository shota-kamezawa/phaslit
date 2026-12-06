import Foundation
import Observation
import PhaslitDSP

/// Manages built-in and user spatial presets along with active preset selection tracking.
@MainActor
@Observable
final class SpatialPresetController {
    private(set) var library: SpatialPresetLibrary
    private(set) var selectedPresetID: String?

    init(
        userPresets: [SpatialPreset] = [],
        persistedSelectedPresetID: String? = nil,
        resolvedParameters: SpatialParameters = SpatialParameters()
    ) {
        let library = SpatialPresetLibrary(userPresets: userPresets)
        self.library = library
        if let persistedSelectedPresetID,
            let matchedPreset = library.preset(withID: persistedSelectedPresetID),
            matchedPreset.parameters.matchesAudioSettings(of: resolvedParameters)
        {
            self.selectedPresetID = persistedSelectedPresetID
        } else {
            self.selectedPresetID = nil
        }
    }

    var builtInPresets: [SpatialPreset] {
        library.builtInPresets
    }

    var userPresets: [SpatialPreset] {
        library.userPresets
    }

    var allPresets: [SpatialPreset] {
        library.allPresets
    }

    var selectedPreset: SpatialPreset? {
        guard let selectedPresetID else {
            return nil
        }
        return library.preset(withID: selectedPresetID)
    }

    var canModifySelectedPreset: Bool {
        selectedPreset?.isBuiltIn == false
    }

    var menuBarPresetLabel: String {
        selectedPreset?.name ?? "カスタム"
    }

    /// Resolves and selects the preset with `id`, returning the merged parameters to apply.
    func applyPreset(id: String, to currentParameters: SpatialParameters) -> SpatialParameters? {
        guard let preset = library.preset(withID: id) else {
            return nil
        }
        selectedPresetID = preset.id
        return currentParameters.applyingPresetParameters(preset.parameters)
    }

    @discardableResult
    func savePreset(name: String, parameters: SpatialParameters) throws(PresetValidationError) -> SpatialPreset {
        let created = try library.addUserPreset(name: name, parameters: parameters)
        selectedPresetID = created.id
        return created
    }

    @discardableResult
    func overwriteUserPreset(id: String, parameters: SpatialParameters) throws(PresetValidationError) -> SpatialPreset {
        let updated = try library.updateUserPresetParameters(id: id, parameters: parameters)
        selectedPresetID = updated.id
        return updated
    }

    @discardableResult
    func renameUserPreset(id: String, to newName: String) throws(PresetValidationError) -> SpatialPreset {
        try library.renameUserPreset(id: id, to: newName)
    }

    @discardableResult
    func deleteUserPreset(id: String) throws(PresetValidationError) -> SpatialPreset {
        let deleted = try library.deleteUserPreset(id: id)
        if selectedPresetID == deleted.id {
            selectedPresetID = nil
        }
        return deleted
    }

    /// Clears `selectedPresetID` when manual DSP edits diverge from the currently selected preset.
    func reconcileSelection(for parameters: SpatialParameters) {
        if let activeID = selectedPresetID,
            let activePreset = library.preset(withID: activeID),
            !activePreset.parameters.matchesAudioSettings(of: parameters)
        {
            selectedPresetID = nil
        }
    }
}

// MARK: - PhaslitViewModel Preset Forwarding

extension PhaslitViewModel {
    var presetLibrary: SpatialPresetLibrary {
        presetController.library
    }

    var selectedPresetID: String? {
        presetController.selectedPresetID
    }

    var builtInPresets: [SpatialPreset] {
        presetController.builtInPresets
    }

    var userPresets: [SpatialPreset] {
        presetController.userPresets
    }

    var allPresets: [SpatialPreset] {
        presetController.allPresets
    }

    var selectedPreset: SpatialPreset? {
        presetController.selectedPreset
    }

    var canModifySelectedPreset: Bool {
        presetController.canModifySelectedPreset
    }

    var menuBarPresetLabel: String {
        presetController.menuBarPresetLabel
    }

    @discardableResult
    func applyPreset(id: String) -> Bool {
        guard let next = presetController.applyPreset(id: id, to: parameters) else {
            return false
        }
        applyResolvedPresetParameters(next)
        return true
    }

    @discardableResult
    func saveCurrentAsPreset(name: String) throws(PresetValidationError) -> SpatialPreset {
        let created = try presetController.savePreset(name: name, parameters: parameters)
        persistSettings()
        return created
    }

    @discardableResult
    func overwriteUserPreset(id: String) throws(PresetValidationError) -> SpatialPreset {
        let updated = try presetController.overwriteUserPreset(id: id, parameters: parameters)
        persistSettings()
        return updated
    }

    @discardableResult
    func renameUserPreset(id: String, to newName: String) throws(PresetValidationError) -> SpatialPreset {
        let renamed = try presetController.renameUserPreset(id: id, to: newName)
        persistSettings()
        return renamed
    }

    @discardableResult
    func deleteUserPreset(id: String) throws(PresetValidationError) -> SpatialPreset {
        let deleted = try presetController.deleteUserPreset(id: id)
        persistSettings()
        return deleted
    }
}
