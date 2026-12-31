import Foundation
import PhaslitDSP
import PhaslitLocalization

/// Validation errors returned when creating, renaming, updating, or deleting presets.
package enum PresetValidationError: LocalizedError, Equatable, Sendable {
    case emptyName
    case nameTooLong(maxLength: Int)
    case duplicateName(String)
    case builtInReadOnly
    case presetNotFound

    package var errorDescription: String? {
        switch self {
        case .emptyName:
            return PhaslitL10n.string("error.preset.emptyName")
        case .nameTooLong(let maxLength):
            return PhaslitL10n.format("error.preset.nameTooLong", maxLength)
        case .duplicateName(let name):
            return PhaslitL10n.format("error.preset.duplicateName", name)
        case .builtInReadOnly:
            return PhaslitL10n.string("error.preset.builtInReadOnly")
        case .presetNotFound:
            return PhaslitL10n.string("error.preset.notFound")
        }
    }
}

/// Named collection of DSP parameters representing either a built-in or user-created preset.
package struct SpatialPreset: Identifiable, Codable, Equatable, Sendable {
    package static let maxNameLength = 60

    package let id: String
    package var name: String
    package var parameters: SpatialParameters
    package let isBuiltIn: Bool

    package init(id: String, name: String, parameters: SpatialParameters, isBuiltIn: Bool) {
        self.id = id
        self.name = name
        self.parameters = parameters.normalizedForPreset
        self.isBuiltIn = isBuiltIn
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case parameters
        case isBuiltIn
    }

    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedID = try container.decode(String.self, forKey: .id)
        let decodedName = try container.decode(String.self, forKey: .name)
        let decodedParameters =
            (try? container.decodeIfPresent(SpatialParameters.self, forKey: .parameters)) ?? SpatialParameters()
        let decodedIsBuiltIn = (try? container.decodeIfPresent(Bool.self, forKey: .isBuiltIn)) ?? false

        self.init(
            id: decodedID,
            name: decodedName,
            parameters: decodedParameters,
            isBuiltIn: decodedIsBuiltIn
        )
    }

    package static let builtInPresets: [SpatialPreset] = [
        SpatialPreset(
            id: "builtin.vocal-isolate",
            name: "Vocal Isolate",
            parameters: SpatialParameters(
                pan: 0.0,
                width: 0.30,
                mode: .isolate,
                depth: 1.0,
                monoMonitor: false,
                bypass: false,
                hpfEnabled: true,
                hpfFrequencyHz: 150.0,
                lpfEnabled: false,
                lpfFrequencyHz: SpatialParameters.defaultLPFFrequencyHz
            ),
            isBuiltIn: true
        ),
        SpatialPreset(
            id: "builtin.vocal-cut",
            name: "Vocal Cut",
            parameters: SpatialParameters(
                pan: 0.0,
                width: 0.35,
                mode: .cut,
                depth: 1.0,
                monoMonitor: false,
                bypass: false,
                hpfEnabled: true,
                hpfFrequencyHz: 150.0,
                lpfEnabled: false,
                lpfFrequencyHz: SpatialParameters.defaultLPFFrequencyHz
            ),
            isBuiltIn: true
        ),
        SpatialPreset(
            id: "builtin.left-guitar",
            name: "Left Guitar",
            parameters: SpatialParameters(
                pan: -0.90,
                width: 0.60,
                mode: .isolate,
                depth: 1.0,
                monoMonitor: false,
                bypass: false,
                hpfEnabled: true,
                hpfFrequencyHz: 100.0,
                lpfEnabled: false,
                lpfFrequencyHz: SpatialParameters.defaultLPFFrequencyHz
            ),
            isBuiltIn: true
        ),
        SpatialPreset(
            id: "builtin.right-guitar",
            name: "Right Guitar",
            parameters: SpatialParameters(
                pan: 0.90,
                width: 0.60,
                mode: .isolate,
                depth: 1.0,
                monoMonitor: false,
                bypass: false,
                hpfEnabled: true,
                hpfFrequencyHz: 100.0,
                lpfEnabled: false,
                lpfFrequencyHz: SpatialParameters.defaultLPFFrequencyHz
            ),
            isBuiltIn: true
        ),
        SpatialPreset(
            id: "builtin.bass-focus",
            name: "Bass Focus",
            parameters: SpatialParameters(
                pan: 0.0,
                width: 0.45,
                mode: .isolate,
                depth: 1.0,
                monoMonitor: true,
                bypass: false,
                hpfEnabled: false,
                hpfFrequencyHz: SpatialParameters.defaultHPFFrequencyHz,
                lpfEnabled: true,
                lpfFrequencyHz: 250.0
            ),
            isBuiltIn: true
        ),
        SpatialPreset(
            id: "builtin.flat",
            name: "Flat",
            parameters: SpatialParameters(
                pan: 0.0,
                width: SpatialParameters.defaultWidth,
                mode: .isolate,
                depth: 0.0,
                monoMonitor: false,
                bypass: false,
                hpfEnabled: false,
                hpfFrequencyHz: SpatialParameters.defaultHPFFrequencyHz,
                lpfEnabled: false,
                lpfFrequencyHz: SpatialParameters.defaultLPFFrequencyHz
            ),
            isBuiltIn: true
        ),
        SpatialPreset(
            id: "builtin.mono-lead-riff",
            name: "Mono Lead / Riff",
            parameters: SpatialParameters(
                pan: 0.68,
                width: 0.68,
                mode: .isolate,
                axis: .motion,
                depth: 0.95,
                monoMonitor: false,
                bypass: false,
                hpfEnabled: true,
                hpfFrequencyHz: 180.0,
                lpfEnabled: false,
                lpfFrequencyHz: SpatialParameters.defaultLPFFrequencyHz
            ),
            isBuiltIn: true
        ),
        SpatialPreset(
            id: "builtin.mono-backing",
            name: "Mono Backing",
            parameters: SpatialParameters(
                pan: 0.68,
                width: 0.72,
                mode: .cut,
                axis: .motion,
                depth: 0.95,
                monoMonitor: false,
                bypass: false,
                hpfEnabled: false,
                hpfFrequencyHz: SpatialParameters.defaultHPFFrequencyHz,
                lpfEnabled: false,
                lpfFrequencyHz: SpatialParameters.defaultLPFFrequencyHz
            ),
            isBuiltIn: true
        ),
    ]

    package static let builtInPresetIDs: Set<String> = Set(builtInPresets.map(\.id))

    package static func sanitizeName(_ rawName: String) -> String {
        rawName.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Manages built-in presets and CRUD operations for user-defined presets.
package struct SpatialPresetLibrary: Equatable, Sendable {
    package let builtInPresets: [SpatialPreset]
    package private(set) var userPresets: [SpatialPreset]

    package init(
        builtInPresets: [SpatialPreset] = SpatialPreset.builtInPresets,
        userPresets: [SpatialPreset] = []
    ) {
        self.builtInPresets = builtInPresets
        self.userPresets = Self.sanitizeUserPresets(userPresets, builtInPresets: builtInPresets)
    }

    package var allPresets: [SpatialPreset] {
        builtInPresets + userPresets
    }

    package func preset(withID id: String) -> SpatialPreset? {
        allPresets.first { $0.id == id }
    }

    package func matchingPreset(for parameters: SpatialParameters) -> SpatialPreset? {
        allPresets.first { $0.parameters.matchesAudioSettings(of: parameters) }
    }

    @discardableResult
    package mutating func addUserPreset(
        name rawName: String,
        parameters: SpatialParameters,
        id: String = "user.\(UUID().uuidString.lowercased())"
    ) throws(PresetValidationError) -> SpatialPreset {
        let validatedName = try validateName(rawName, excludingPresetID: nil)
        let resolvedID =
            builtInPresets.contains(where: { $0.id == id }) || userPresets.contains(where: { $0.id == id })
            ? "user.\(UUID().uuidString.lowercased())"
            : id
        let preset = SpatialPreset(
            id: resolvedID,
            name: validatedName,
            parameters: parameters.normalizedForPreset,
            isBuiltIn: false
        )
        userPresets.append(preset)
        return preset
    }

    @discardableResult
    package mutating func renameUserPreset(id: String, to rawName: String) throws(PresetValidationError)
        -> SpatialPreset
    {
        if builtInPresets.contains(where: { $0.id == id }) {
            throw .builtInReadOnly
        }
        guard let index = userPresets.firstIndex(where: { $0.id == id }) else {
            throw .presetNotFound
        }
        let validatedName = try validateName(rawName, excludingPresetID: id)
        userPresets[index].name = validatedName
        return userPresets[index]
    }

    @discardableResult
    package mutating func updateUserPresetParameters(
        id: String,
        parameters: SpatialParameters
    ) throws(PresetValidationError) -> SpatialPreset {
        if builtInPresets.contains(where: { $0.id == id }) {
            throw .builtInReadOnly
        }
        guard let index = userPresets.firstIndex(where: { $0.id == id }) else {
            throw .presetNotFound
        }
        userPresets[index].parameters = parameters.normalizedForPreset
        return userPresets[index]
    }

    @discardableResult
    package mutating func deleteUserPreset(id: String) throws(PresetValidationError) -> SpatialPreset {
        if builtInPresets.contains(where: { $0.id == id }) {
            throw .builtInReadOnly
        }
        guard let index = userPresets.firstIndex(where: { $0.id == id }) else {
            throw .presetNotFound
        }
        return userPresets.remove(at: index)
    }

    private func validateName(_ rawName: String, excludingPresetID: String?) throws(PresetValidationError) -> String {
        let sanitized = SpatialPreset.sanitizeName(rawName)
        guard !sanitized.isEmpty else {
            throw .emptyName
        }
        guard sanitized.count <= SpatialPreset.maxNameLength else {
            throw .nameTooLong(maxLength: SpatialPreset.maxNameLength)
        }
        let isDuplicate = allPresets.contains { existing in
            if existing.id == excludingPresetID {
                return false
            }
            return existing.name.localizedCaseInsensitiveCompare(sanitized) == .orderedSame
        }
        if isDuplicate {
            throw .duplicateName(sanitized)
        }
        return sanitized
    }

    package static func sanitizeUserPresets(
        _ rawPresets: [SpatialPreset],
        builtInPresets: [SpatialPreset] = SpatialPreset.builtInPresets
    ) -> [SpatialPreset] {
        let reservedIDs = Set(builtInPresets.map(\.id))
        var seenIDs = reservedIDs
        var seenNames = Set(builtInPresets.map { $0.name.lowercased() })
        var cleaned: [SpatialPreset] = []

        for raw in rawPresets {
            let trimmedID = raw.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedName = SpatialPreset.sanitizeName(raw.name)
            guard !trimmedID.isEmpty, !trimmedName.isEmpty else {
                continue
            }
            let boundedName =
                trimmedName.count > SpatialPreset.maxNameLength
                ? String(trimmedName.prefix(SpatialPreset.maxNameLength))
                : trimmedName
            let normalizedKey = boundedName.lowercased()
            guard !seenIDs.contains(trimmedID), !seenNames.contains(normalizedKey) else {
                continue
            }
            seenIDs.insert(trimmedID)
            seenNames.insert(normalizedKey)
            cleaned.append(
                SpatialPreset(
                    id: trimmedID,
                    name: boundedName,
                    parameters: raw.parameters.normalizedForPreset,
                    isBuiltIn: false
                )
            )
        }

        return cleaned
    }
}
