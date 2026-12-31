import Foundation
import Observation
import PhaslitDSP
import PhaslitLocalization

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
        selectedPreset?.name ?? PhaslitL10n.string("preset.custom")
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
    package var presetLibrary: SpatialPresetLibrary {
        presetController.library
    }

    package var selectedPresetID: String? {
        presetController.selectedPresetID
    }

    package var builtInPresets: [SpatialPreset] {
        presetController.builtInPresets
    }

    package var userPresets: [SpatialPreset] {
        presetController.userPresets
    }

    package var allPresets: [SpatialPreset] {
        presetController.allPresets
    }

    /// First 9 presets in display order (built-in presets followed by user presets) bound to `⌘1`...`⌘9`.
    package var shortcutPresets: [SpatialPreset] {
        Array(presetController.allPresets.prefix(9))
    }

    package var selectedPreset: SpatialPreset? {
        presetController.selectedPreset
    }

    package var canModifySelectedPreset: Bool {
        presetController.canModifySelectedPreset
    }

    package var menuBarPresetLabel: String {
        presetController.menuBarPresetLabel
    }

    @discardableResult
    package func applyPreset(id: String) -> Bool {
        guard let next = presetController.applyPreset(id: id, to: parameters) else {
            return false
        }
        applyResolvedPresetParameters(next)
        return true
    }

    /// Applies the preset at a 1-based shortcut slot (`1...9`) in `shortcutPresets` order.
    @discardableResult
    package func applyPreset(atShortcutSlot slot: Int) -> Bool {
        let index = slot - 1
        let presets = shortcutPresets
        guard index >= 0, index < presets.count else {
            return false
        }
        return applyPreset(id: presets[index].id)
    }

    @discardableResult
    package func saveCurrentAsPreset(name: String) throws(PresetValidationError) -> SpatialPreset {
        let created = try presetController.savePreset(name: name, parameters: parameters)
        persistSettings()
        return created
    }

    @discardableResult
    package func overwriteUserPreset(id: String) throws(PresetValidationError) -> SpatialPreset {
        let updated = try presetController.overwriteUserPreset(id: id, parameters: parameters)
        persistSettings()
        return updated
    }

    @discardableResult
    package func renameUserPreset(id: String, to newName: String) throws(PresetValidationError) -> SpatialPreset {
        let renamed = try presetController.renameUserPreset(id: id, to: newName)
        persistSettings()
        return renamed
    }

    @discardableResult
    package func deleteUserPreset(id: String) throws(PresetValidationError) -> SpatialPreset {
        let deleted = try presetController.deleteUserPreset(id: id)
        persistSettings()
        return deleted
    }
}
