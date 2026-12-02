import Foundation
import PhaslitAudio
import PhaslitDSP

/// Stable representation of an `AudioCaptureSource` that survives process restarts (PID/ObjectID changes).
enum PersistedAudioCaptureSource: Codable, Equatable, Sendable {
    case systemAudio
    case process(bundleID: String?, name: String)

    init(source: AudioCaptureSource) {
        switch source {
        case .systemAudio:
            self = .systemAudio
        case .process(let process):
            let normalizedBundleID = process.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedBundleID = (normalizedBundleID?.isEmpty == false) ? normalizedBundleID : nil
            let normalizedName = process.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if resolvedBundleID == nil && normalizedName.isEmpty {
                self = .systemAudio
            } else {
                self = .process(bundleID: resolvedBundleID, name: normalizedName)
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case bundleID
        case name
    }

    private enum Kind: String, Codable {
        case systemAudio
        case process
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let rawKind = try? container.decodeIfPresent(String.self, forKey: .kind),
            let kind = Kind(rawValue: rawKind)
        else {
            self = .systemAudio
            return
        }

        switch kind {
        case .systemAudio:
            self = .systemAudio
        case .process:
            let rawBundleID = (try? container.decodeIfPresent(String.self, forKey: .bundleID))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let bundleID = (rawBundleID?.isEmpty == false) ? rawBundleID : nil
            let name =
                (try? container.decodeIfPresent(String.self, forKey: .name))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if bundleID == nil && name.isEmpty {
                self = .systemAudio
            } else {
                self = .process(bundleID: bundleID, name: name)
            }
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .systemAudio:
            try container.encode(Kind.systemAudio, forKey: .kind)
        case .process(let bundleID, let name):
            try container.encode(Kind.process, forKey: .kind)
            try container.encodeIfPresent(bundleID, forKey: .bundleID)
            try container.encode(name, forKey: .name)
        }
    }

    /// Resolves this persisted source against the currently discovered audio processes.
    ///
    /// Returns `nil` when a persisted process is not currently running so callers can fall back safely.
    func resolve(in processes: [AudioProcess]) -> AudioCaptureSource? {
        switch self {
        case .systemAudio:
            return .systemAudio
        case .process(let bundleID, let name):
            if let bundleID, !bundleID.isEmpty {
                let bundleMatches = processes.filter { $0.bundleID == bundleID }
                if let best = Self.selectBestMatch(from: bundleMatches, preferredName: name) {
                    return .process(best)
                }
            }
            if !name.isEmpty {
                let nameMatches = processes.filter {
                    $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
                }
                if let best = Self.selectBestMatch(from: nameMatches, preferredName: name) {
                    return .process(best)
                }
            }
            return nil
        }
    }

    private static func selectBestMatch(from candidates: [AudioProcess], preferredName: String) -> AudioProcess? {
        guard !candidates.isEmpty else {
            return nil
        }
        return candidates.sorted { lhs, rhs in
            if lhs.isRunningOutput != rhs.isRunningOutput {
                return lhs.isRunningOutput && !rhs.isRunningOutput
            }
            if !preferredName.isEmpty {
                let lhsExact = lhs.name == preferredName
                let rhsExact = rhs.name == preferredName
                if lhsExact != rhsExact {
                    return lhsExact && !rhsExact
                }
            }
            return lhs.id < rhs.id
        }.first
    }
}

/// Top-level persisted application settings snapshot stored as JSON in `UserDefaults`.
struct PersistedAppSettings: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var parameters: SpatialParameters
    var selectedSource: PersistedAudioCaptureSource
    var visualizationMode: SpatialVisualizationMode
    var selectedPresetID: String?
    var userPresets: [SpatialPreset]
    var menuBarResidentEnabled: Bool
    var hideDockIconWhenWindowClosed: Bool
    var inputMode: AudioInputMode
    var isFrequencyFilterExpanded: Bool

    init(
        schemaVersion: Int = PersistedAppSettings.currentSchemaVersion,
        parameters: SpatialParameters = SpatialParameters(),
        selectedSource: PersistedAudioCaptureSource = .systemAudio,
        visualizationMode: SpatialVisualizationMode = .map2D,
        selectedPresetID: String? = nil,
        userPresets: [SpatialPreset] = [],
        menuBarResidentEnabled: Bool = false,
        hideDockIconWhenWindowClosed: Bool = false,
        inputMode: AudioInputMode = .liveCapture,
        isFrequencyFilterExpanded: Bool = true
    ) {
        self.schemaVersion = schemaVersion
        self.parameters = parameters
        self.selectedSource = selectedSource
        self.visualizationMode = visualizationMode
        let sanitizedUserPresets = SpatialPresetLibrary.sanitizeUserPresets(userPresets)
        self.userPresets = sanitizedUserPresets
        let validIDs = SpatialPreset.builtInPresetIDs.union(sanitizedUserPresets.map(\.id))
        if let selectedPresetID, validIDs.contains(selectedPresetID) {
            self.selectedPresetID = selectedPresetID
        } else {
            self.selectedPresetID = nil
        }
        self.menuBarResidentEnabled = menuBarResidentEnabled
        self.hideDockIconWhenWindowClosed = hideDockIconWhenWindowClosed
        self.inputMode = inputMode
        self.isFrequencyFilterExpanded = isFrequencyFilterExpanded
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case parameters
        case selectedSource
        case visualizationMode
        case selectedPresetID
        case userPresets
        case menuBarResidentEnabled
        case hideDockIconWhenWindowClosed
        case inputMode
        case isFrequencyFilterExpanded
    }

    private struct LossyPresetEntry: Decodable {
        let preset: SpatialPreset?

        init(from decoder: any Decoder) throws {
            self.preset = try? SpatialPreset(from: decoder)
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        let decodedSchemaVersion =
            (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? Self.currentSchemaVersion
        let decodedParameters =
            (try? container.decodeIfPresent(SpatialParameters.self, forKey: .parameters)) ?? SpatialParameters()
        let decodedSource =
            (try? container.decodeIfPresent(PersistedAudioCaptureSource.self, forKey: .selectedSource)) ?? .systemAudio
        let decodedVisualizationMode: SpatialVisualizationMode
        if let rawMode = try? container.decodeIfPresent(String.self, forKey: .visualizationMode),
            let parsedMode = SpatialVisualizationMode(rawValue: rawMode)
        {
            decodedVisualizationMode = parsedMode
        } else {
            decodedVisualizationMode = .map2D
        }
        let decodedSelectedPresetID = try? container.decodeIfPresent(String.self, forKey: .selectedPresetID)
        let decodedLossyPresets =
            (try? container.decodeIfPresent([LossyPresetEntry].self, forKey: .userPresets)) ?? []
        let decodedUserPresets = decodedLossyPresets.compactMap(\.preset)
        let decodedMenuBarResidentEnabled =
            (try? container.decodeIfPresent(Bool.self, forKey: .menuBarResidentEnabled)) ?? false
        let decodedHideDockIconWhenWindowClosed =
            (try? container.decodeIfPresent(Bool.self, forKey: .hideDockIconWhenWindowClosed)) ?? false
        let decodedInputMode: AudioInputMode
        if let rawMode = try? container.decodeIfPresent(String.self, forKey: .inputMode),
            let parsedMode = AudioInputMode(rawValue: rawMode)
        {
            decodedInputMode = parsedMode
        } else {
            decodedInputMode = .liveCapture
        }
        let decodedFrequencyFilterExpanded =
            (try? container.decodeIfPresent(Bool.self, forKey: .isFrequencyFilterExpanded)) ?? true

        self.init(
            schemaVersion: decodedSchemaVersion,
            parameters: decodedParameters,
            selectedSource: decodedSource,
            visualizationMode: decodedVisualizationMode,
            selectedPresetID: decodedSelectedPresetID,
            userPresets: decodedUserPresets,
            menuBarResidentEnabled: decodedMenuBarResidentEnabled,
            hideDockIconWhenWindowClosed: decodedHideDockIconWhenWindowClosed,
            inputMode: decodedInputMode,
            isFrequencyFilterExpanded: decodedFrequencyFilterExpanded
        )
    }
}

/// Persistence abstraction for reading and writing `PersistedAppSettings`.
protocol SettingsPersisting: Sendable {
    func load() -> PersistedAppSettings
    func save(_ settings: PersistedAppSettings)
}

/// `UserDefaults`-backed JSON store with safe fallback to defaults on missing or corrupted data.
final class UserDefaultsSettingsStore: SettingsPersisting, @unchecked Sendable {
    static let defaultStorageKey = "dev.phaslit.app.settings.v1"

    private let userDefaults: UserDefaults
    private let storageKey: String
    private let lock = NSLock()

    init(
        userDefaults: UserDefaults = .standard,
        storageKey: String = UserDefaultsSettingsStore.defaultStorageKey
    ) {
        self.userDefaults = userDefaults
        self.storageKey = storageKey
    }

    func load() -> PersistedAppSettings {
        lock.lock()
        let data = userDefaults.data(forKey: storageKey)
        lock.unlock()

        guard let data, !data.isEmpty else {
            return PersistedAppSettings()
        }
        do {
            return try JSONDecoder().decode(PersistedAppSettings.self, from: data)
        } catch {
            return PersistedAppSettings()
        }
    }

    func save(_ settings: PersistedAppSettings) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(settings) else {
            return
        }
        lock.lock()
        userDefaults.set(data, forKey: storageKey)
        lock.unlock()
    }
}

/// Thread-safe in-memory settings store for isolated unit tests and previews.
final class InMemorySettingsStore: SettingsPersisting, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: PersistedAppSettings
    private var _saveCount = 0

    var saveCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _saveCount
    }

    init(initial: PersistedAppSettings = PersistedAppSettings()) {
        self.storage = initial
    }

    func load() -> PersistedAppSettings {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func save(_ settings: PersistedAppSettings) {
        lock.lock()
        storage = settings
        _saveCount += 1
        lock.unlock()
    }
}
