import Foundation
import PhaslitDSP
import PhaslitInputMonitor
import PhaslitLiveCapture

/// Stable representation of an `AudioCaptureSource` that survives process restarts (PID/ObjectID changes).
package enum PersistedAudioCaptureSource: Codable, Equatable, Sendable {
    case systemAudio
    case process(bundleID: String?, name: String)

    package init(source: AudioCaptureSource) {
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

    package init(from decoder: any Decoder) throws {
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

    package func encode(to encoder: any Encoder) throws {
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
    package func resolve(in processes: [AudioProcess]) -> AudioCaptureSource? {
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

/// Persisted hardware input monitoring preferences.
///
/// Monitoring ON/OFF state is intentionally excluded so Phaslit always launches with input
/// monitoring disabled to prevent unexpected acoustic feedback.
package struct PersistedInputMonitorSettings: Codable, Equatable, Sendable {
    package var selectedInputDeviceUID: String?
    package var channelRouting: InputMonitorChannelRouting
    package var gain: Float
    package var bufferSize: InputMonitorBufferSize
    package var isExpanded: Bool

    package init(
        selectedInputDeviceUID: String? = nil,
        channelRouting: InputMonitorChannelRouting = .default,
        gain: Float = InputMonitorParameters.defaultGain,
        bufferSize: InputMonitorBufferSize = .default,
        isExpanded: Bool = false
    ) {
        let trimmedUID = selectedInputDeviceUID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.selectedInputDeviceUID = (trimmedUID?.isEmpty == false) ? trimmedUID : nil
        self.channelRouting = channelRouting
        self.gain = InputMonitorParameters.sanitizeGain(gain)
        self.bufferSize = bufferSize
        self.isExpanded = isExpanded
    }

    private enum CodingKeys: String, CodingKey {
        case selectedInputDeviceUID
        case channelRouting
        case gain
        case bufferSize
        case isExpanded
    }

    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        let decodedUID = try? container.decodeIfPresent(String.self, forKey: .selectedInputDeviceUID)
        let decodedRouting =
            (try? container.decodeIfPresent(InputMonitorChannelRouting.self, forKey: .channelRouting)) ?? .default
        let decodedGain: Float
        if let rawGain = try? container.decodeIfPresent(Double.self, forKey: .gain) {
            decodedGain = Float(rawGain)
        } else {
            decodedGain = InputMonitorParameters.defaultGain
        }
        let decodedBufferSize: InputMonitorBufferSize
        if let rawBufferFrames = try? container.decodeIfPresent(UInt32.self, forKey: .bufferSize),
            let parsedBufferSize = InputMonitorBufferSize(rawValue: rawBufferFrames)
        {
            decodedBufferSize = parsedBufferSize
        } else {
            decodedBufferSize = .default
        }
        let decodedExpanded = (try? container.decodeIfPresent(Bool.self, forKey: .isExpanded)) ?? false

        self.init(
            selectedInputDeviceUID: decodedUID,
            channelRouting: decodedRouting,
            gain: decodedGain,
            bufferSize: decodedBufferSize,
            isExpanded: decodedExpanded
        )
    }

    package func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(selectedInputDeviceUID, forKey: .selectedInputDeviceUID)
        try container.encode(channelRouting, forKey: .channelRouting)
        try container.encode(gain, forKey: .gain)
        try container.encode(bufferSize.rawValue, forKey: .bufferSize)
        try container.encode(isExpanded, forKey: .isExpanded)
    }
}

/// Top-level persisted application settings snapshot stored as JSON in `UserDefaults`.
package struct PersistedAppSettings: Codable, Equatable, Sendable {
    package static let currentSchemaVersion = 1

    package var schemaVersion: Int
    package var parameters: SpatialParameters
    package var selectedSource: PersistedAudioCaptureSource
    package var visualizationMode: SpatialVisualizationMode
    package var selectedPresetID: String?
    package var userPresets: [SpatialPreset]
    package var menuBarResidentEnabled: Bool
    package var hideDockIconWhenWindowClosed: Bool
    package var inputMode: AudioInputMode
    package var isFrequencyFilterExpanded: Bool
    package var fftPreset: DSPFFTPreset
    package var inputMonitor: PersistedInputMonitorSettings
    package var selectedOutputDeviceUID: String?
    package var checkForUpdatesOnLaunch: Bool

    package init(
        schemaVersion: Int = PersistedAppSettings.currentSchemaVersion,
        parameters: SpatialParameters = SpatialParameters(),
        selectedSource: PersistedAudioCaptureSource = .systemAudio,
        visualizationMode: SpatialVisualizationMode = .map2D,
        selectedPresetID: String? = nil,
        userPresets: [SpatialPreset] = [],
        menuBarResidentEnabled: Bool = false,
        hideDockIconWhenWindowClosed: Bool = false,
        inputMode: AudioInputMode = .liveCapture,
        isFrequencyFilterExpanded: Bool = true,
        fftPreset: DSPFFTPreset = .standard,
        inputMonitor: PersistedInputMonitorSettings = PersistedInputMonitorSettings(),
        selectedOutputDeviceUID: String? = nil,
        checkForUpdatesOnLaunch: Bool = true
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
        self.fftPreset = fftPreset
        self.inputMonitor = inputMonitor
        let trimmedOutputUID = selectedOutputDeviceUID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.selectedOutputDeviceUID = (trimmedOutputUID?.isEmpty == false) ? trimmedOutputUID : nil
        self.checkForUpdatesOnLaunch = checkForUpdatesOnLaunch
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
        case fftPreset
        case inputMonitor
        case selectedOutputDeviceUID
        case checkForUpdatesOnLaunch
    }

    private struct LossyPresetEntry: Decodable {
        let preset: SpatialPreset?

        init(from decoder: any Decoder) throws {
            self.preset = try? SpatialPreset(from: decoder)
        }
    }

    package init(from decoder: any Decoder) throws {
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
        let decodedFFTPreset: DSPFFTPreset
        if let rawPreset = try? container.decodeIfPresent(String.self, forKey: .fftPreset),
            let parsedPreset = DSPFFTPreset(rawValue: rawPreset)
        {
            decodedFFTPreset = parsedPreset
        } else {
            decodedFFTPreset = .standard
        }
        let decodedInputMonitor =
            (try? container.decodeIfPresent(PersistedInputMonitorSettings.self, forKey: .inputMonitor))
            ?? PersistedInputMonitorSettings()
        let decodedSelectedOutputDeviceUID =
            try? container.decodeIfPresent(String.self, forKey: .selectedOutputDeviceUID)
        let decodedCheckForUpdatesOnLaunch =
            (try? container.decodeIfPresent(Bool.self, forKey: .checkForUpdatesOnLaunch)) ?? true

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
            isFrequencyFilterExpanded: decodedFrequencyFilterExpanded,
            fftPreset: decodedFFTPreset,
            inputMonitor: decodedInputMonitor,
            selectedOutputDeviceUID: decodedSelectedOutputDeviceUID,
            checkForUpdatesOnLaunch: decodedCheckForUpdatesOnLaunch
        )
    }
}

/// Persistence abstraction for reading and writing `PersistedAppSettings`.
package protocol SettingsPersisting: Sendable {
    func load() -> PersistedAppSettings
    func save(_ settings: PersistedAppSettings)
}

/// `UserDefaults`-backed JSON store with safe fallback to defaults on missing or corrupted data.
///
/// When the primary storage key does not exist yet, performs a one-way fallback read from the legacy
/// `dev.phaslit.app` preferences domain / key and migrates valid settings into the new key.
package final class UserDefaultsSettingsStore: SettingsPersisting, @unchecked Sendable {
    package static let defaultStorageKey = "io.github.shota-kamezawa.phaslit.settings.v1"
    /// Legacy bundle domain used up to v0.3.0 (referenced solely for one-way settings migration).
    package static let legacyDomainName = "dev.phaslit.app"
    /// Legacy storage key used up to v0.3.0 (referenced solely for one-way settings migration).
    package static let legacyStorageKey = "dev.phaslit.app.settings.v1"

    private let userDefaults: UserDefaults
    private let storageKey: String
    private let legacyUserDefaults: UserDefaults?
    private let legacyStorageKey: String?
    private let lock = NSLock()

    package init(
        userDefaults: UserDefaults = .standard,
        storageKey: String = UserDefaultsSettingsStore.defaultStorageKey,
        legacyUserDefaults: UserDefaults? = nil,
        legacyStorageKey: String? = UserDefaultsSettingsStore.legacyStorageKey
    ) {
        self.userDefaults = userDefaults
        self.storageKey = storageKey
        if let legacyUserDefaults {
            self.legacyUserDefaults = legacyUserDefaults
        } else if userDefaults === UserDefaults.standard,
            Bundle.main.bundleIdentifier != Self.legacyDomainName
        {
            self.legacyUserDefaults = UserDefaults(suiteName: Self.legacyDomainName)
        } else {
            self.legacyUserDefaults = nil
        }
        self.legacyStorageKey = legacyStorageKey
    }

    package func load() -> PersistedAppSettings {
        lock.lock()
        let hasPrimaryEntry = userDefaults.object(forKey: storageKey) != nil
        let primaryData = hasPrimaryEntry ? userDefaults.data(forKey: storageKey) : nil
        let sameDomainLegacyData: Data?
        let legacyDomainData: Data?
        if !hasPrimaryEntry, let legacyStorageKey, !legacyStorageKey.isEmpty {
            sameDomainLegacyData =
                (legacyStorageKey != storageKey) ? userDefaults.data(forKey: legacyStorageKey) : nil
            legacyDomainData =
                (legacyUserDefaults !== userDefaults) ? legacyUserDefaults?.data(forKey: legacyStorageKey) : nil
        } else {
            sameDomainLegacyData = nil
            legacyDomainData = nil
        }
        lock.unlock()

        if hasPrimaryEntry {
            return decodeSettings(from: primaryData) ?? PersistedAppSettings()
        }

        if let migrated = decodeSettings(from: sameDomainLegacyData) ?? decodeSettings(from: legacyDomainData) {
            persistMigratedSettingsIfPrimaryMissing(migrated)
            return migrated
        }

        return PersistedAppSettings()
    }

    package func save(_ settings: PersistedAppSettings) {
        guard let data = encodeSettings(settings) else {
            return
        }
        lock.lock()
        userDefaults.set(data, forKey: storageKey)
        lock.unlock()
    }

    private func decodeSettings(from data: Data?) -> PersistedAppSettings? {
        guard let data, !data.isEmpty else {
            return nil
        }
        return try? JSONDecoder().decode(PersistedAppSettings.self, from: data)
    }

    private func encodeSettings(_ settings: PersistedAppSettings) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(settings)
    }

    private func persistMigratedSettingsIfPrimaryMissing(_ settings: PersistedAppSettings) {
        guard let data = encodeSettings(settings) else {
            return
        }
        lock.lock()
        if userDefaults.object(forKey: storageKey) == nil {
            userDefaults.set(data, forKey: storageKey)
        }
        lock.unlock()
    }
}

/// Thread-safe in-memory settings store for isolated unit tests and previews.
package final class InMemorySettingsStore: SettingsPersisting, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: PersistedAppSettings
    private var _saveCount = 0

    package var saveCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _saveCount
    }

    package init(initial: PersistedAppSettings = PersistedAppSettings()) {
        self.storage = initial
    }

    package func load() -> PersistedAppSettings {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    package func save(_ settings: PersistedAppSettings) {
        lock.lock()
        storage = settings
        _saveCount += 1
        lock.unlock()
    }
}
