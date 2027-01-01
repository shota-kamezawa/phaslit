import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitFilePlayback
import PhaslitInputMonitor
import PhaslitLiveCapture
import Testing

@testable import PhaslitApplication

@Suite("SettingsPersistence and SpatialPresetLibrary Tests")
struct SettingsPersistenceTests {
    @Test("UserDefaultsSettingsStore round-trips all settings fields accurately")
    func userDefaultsStoreRoundTrip() throws {
        let suiteName = "io.github.shota-kamezawa.phaslit.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UserDefaultsSettingsStore(userDefaults: defaults)
        #expect(store.load() == PersistedAppSettings())

        let customParams = SpatialParameters(
            pan: -0.55,
            width: 0.42,
            mode: .cut,
            depth: 0.85,
            monoMonitor: true,
            bypass: true,
            hpfEnabled: true,
            hpfFrequencyHz: 180.0,
            lpfEnabled: true,
            lpfFrequencyHz: 9_200.0,
            makeupGainDb: 4.5
        )
        let userPreset = SpatialPreset(
            id: "user.custom-1",
            name: "Acoustic Focus",
            parameters: customParams,
            isBuiltIn: false
        )
        let expected = PersistedAppSettings(
            schemaVersion: PersistedAppSettings.currentSchemaVersion,
            parameters: customParams,
            selectedSource: .process(bundleID: "com.apple.Music", name: "Music"),
            visualizationMode: .curve1D,
            selectedPresetID: userPreset.id,
            userPresets: [userPreset],
            menuBarResidentEnabled: true,
            hideDockIconWhenWindowClosed: true,
            inputMode: .filePlayback,
            isFrequencyFilterExpanded: false,
            fftPreset: .lowLatency,
            inputMonitor: PersistedInputMonitorSettings(
                selectedInputDeviceUID: "usb-audio-interface-1",
                channelRouting: .ch1And2Stereo,
                gain: 1.4,
                bufferSize: .frames64,
                isExpanded: true
            ),
            selectedOutputDeviceUID: "usb-dac-output-1"
        )

        store.save(expected)
        let loaded = store.load()
        #expect(loaded == expected)
        #expect(loaded.userPresets.first?.parameters.bypass == false)
        #expect(loaded.menuBarResidentEnabled)
        #expect(loaded.hideDockIconWhenWindowClosed)
        #expect(loaded.inputMode == .filePlayback)
        #expect(!loaded.isFrequencyFilterExpanded)
        #expect(loaded.fftPreset == .lowLatency)
        #expect(loaded.inputMonitor.selectedInputDeviceUID == "usb-audio-interface-1")
        #expect(loaded.inputMonitor.channelRouting == .ch1And2Stereo)
        #expect(abs(loaded.inputMonitor.gain - 1.4) < 1e-5)
        #expect(loaded.inputMonitor.bufferSize == .frames64)
        #expect(loaded.inputMonitor.isExpanded)
        #expect(loaded.selectedOutputDeviceUID == "usb-dac-output-1")
    }

    @Test("UserDefaultsSettingsStore falls back safely on empty, invalid, and partially corrupted payloads")
    func userDefaultsStoreCorruptedPayloadsFallback() throws {
        let suiteName = "io.github.shota-kamezawa.phaslit.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UserDefaultsSettingsStore(userDefaults: defaults)

        // Malformed JSON -> defaults.
        defaults.set(Data("{not valid json".utf8), forKey: UserDefaultsSettingsStore.defaultStorageKey)
        #expect(store.load() == PersistedAppSettings())

        // Empty Data -> defaults.
        defaults.set(Data(), forKey: UserDefaultsSettingsStore.defaultStorageKey)
        #expect(store.load() == PersistedAppSettings())

        // Partially corrupted JSON -> valid fields preserved, invalid entries sanitized or dropped.
        let partialCorruptJSON = Data(
            """
            {
                "schemaVersion": 1,
                "parameters": {
                    "pan": -9.5,
                    "width": 0.001,
                    "mode": "invalid",
                    "depth": 0.7,
                    "monoMonitor": true,
                    "bypass": false,
                    "hpfEnabled": true,
                    "hpfFrequencyHz": 1.0,
                    "lpfEnabled": true,
                    "lpfFrequencyHz": 88000.0
                },
                "selectedSource": {
                    "kind": "unknownKind"
                },
                "visualizationMode": "hologram3D",
                "selectedPresetID": "non-existent-id",
                "menuBarResidentEnabled": "not-a-bool",
                "hideDockIconWhenWindowClosed": 123,
                "inputMode": "unknownMode",
                "isFrequencyFilterExpanded": "yes",
                "userPresets": [
                    {
                        "id": "user.valid",
                        "name": "  My Vocal  ",
                        "parameters": { "pan": 0.25, "width": 0.5, "depth": 0.8, "bypass": true },
                        "isBuiltIn": true
                    },
                    {
                        "id": "user.valid",
                        "name": "Duplicate ID",
                        "parameters": {}
                    },
                    {
                        "id": "builtin.vocal-isolate",
                        "name": "Spoof BuiltIn ID",
                        "parameters": {}
                    },
                    {
                        "id": "user.duplicate-builtin-name",
                        "name": "vocal isolate",
                        "parameters": {}
                    },
                    {
                        "id": "user.empty-name",
                        "name": "   ",
                        "parameters": {}
                    },
                    "completely-broken-entry"
                ]
            }
            """.utf8
        )
        defaults.set(partialCorruptJSON, forKey: UserDefaultsSettingsStore.defaultStorageKey)

        let loaded = store.load()
        #expect(loaded.parameters.pan == SpatialParameters.panRange.lowerBound)
        #expect(loaded.parameters.width == SpatialParameters.widthRange.lowerBound)
        #expect(loaded.parameters.mode == .isolate)
        #expect(loaded.parameters.depth == 0.7)
        #expect(loaded.parameters.monoMonitor)
        #expect(loaded.parameters.hpfEnabled)
        #expect(loaded.parameters.hpfFrequencyHz == SpatialParameters.frequencyRange.lowerBound)
        #expect(loaded.parameters.lpfEnabled)
        #expect(loaded.parameters.lpfFrequencyHz == SpatialParameters.frequencyRange.upperBound)
        #expect(loaded.selectedSource == .systemAudio)
        #expect(loaded.visualizationMode == .map2D)
        #expect(loaded.selectedPresetID == nil)
        #expect(!loaded.menuBarResidentEnabled)
        #expect(!loaded.hideDockIconWhenWindowClosed)
        #expect(loaded.inputMode == .liveCapture)
        #expect(loaded.isFrequencyFilterExpanded)

        #expect(loaded.userPresets.count == 1)
        let keptPreset = try #require(loaded.userPresets.first)
        #expect(keptPreset.id == "user.valid")
        #expect(keptPreset.name == "My Vocal")
        #expect(!keptPreset.isBuiltIn)
        #expect(!keptPreset.parameters.bypass)
        #expect(keptPreset.parameters.pan == 0.25)
    }

    @Test("PersistedAppSettings decodes legacy v1 payloads without menu bar residency fields")
    func decodesLegacyV1PayloadWithoutMenuBarFields() throws {
        let suiteName = "io.github.shota-kamezawa.phaslit.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let legacyJSON = Data(
            """
            {
                "schemaVersion": 1,
                "parameters": {
                    "pan": 0.4,
                    "width": 0.35,
                    "mode": "isolate",
                    "depth": 0.9,
                    "monoMonitor": false,
                    "bypass": false,
                    "hpfEnabled": false,
                    "hpfFrequencyHz": 80.0,
                    "lpfEnabled": false,
                    "lpfFrequencyHz": 12000.0
                },
                "selectedSource": {
                    "kind": "systemAudio"
                },
                "visualizationMode": "curve1D",
                "userPresets": []
            }
            """.utf8
        )
        defaults.set(legacyJSON, forKey: UserDefaultsSettingsStore.defaultStorageKey)

        let store = UserDefaultsSettingsStore(userDefaults: defaults)
        let loaded = store.load()
        #expect(loaded.parameters.pan == 0.4)
        #expect(loaded.visualizationMode == .curve1D)
        #expect(!loaded.menuBarResidentEnabled)
        #expect(!loaded.hideDockIconWhenWindowClosed)
        #expect(loaded.inputMode == .liveCapture)
        #expect(loaded.isFrequencyFilterExpanded)
    }

    @Test("UserDefaultsSettingsStore migrates settings one-way from legacy domain and prefers primary key afterward")
    func migratesFromLegacyDomainOneWay() throws {
        let primarySuite = "io.github.shota-kamezawa.phaslit.tests.primary.\(UUID().uuidString)"
        let legacySuite = "io.github.shota-kamezawa.phaslit.tests.legacy.\(UUID().uuidString)"
        let primaryDefaults = try #require(UserDefaults(suiteName: primarySuite))
        let legacyDefaults = try #require(UserDefaults(suiteName: legacySuite))
        defer {
            primaryDefaults.removePersistentDomain(forName: primarySuite)
            legacyDefaults.removePersistentDomain(forName: legacySuite)
        }

        let legacyPreset = SpatialPreset(
            id: "user.legacy-1",
            name: "Legacy Vocal",
            parameters: SpatialParameters(pan: 0.15, width: 0.3, mode: .isolate, depth: 0.85),
            isBuiltIn: false
        )
        let legacySettings = PersistedAppSettings(
            parameters: SpatialParameters(pan: -0.35, width: 0.45, mode: .cut, depth: 0.75, monoMonitor: true),
            selectedSource: .process(bundleID: "com.apple.Music", name: "Music"),
            visualizationMode: .curve1D,
            selectedPresetID: legacyPreset.id,
            userPresets: [legacyPreset],
            menuBarResidentEnabled: true,
            hideDockIconWhenWindowClosed: true,
            inputMode: .filePlayback,
            isFrequencyFilterExpanded: false
        )

        let legacyData = try JSONEncoder().encode(legacySettings)
        legacyDefaults.set(legacyData, forKey: UserDefaultsSettingsStore.legacyStorageKey)

        let store = UserDefaultsSettingsStore(
            userDefaults: primaryDefaults,
            legacyUserDefaults: legacyDefaults
        )

        // First load falls back to legacy domain and migrates into primary storage key.
        let migrated = store.load()
        #expect(migrated == legacySettings)
        #expect(primaryDefaults.data(forKey: UserDefaultsSettingsStore.defaultStorageKey) != nil)
        #expect(legacyDefaults.data(forKey: UserDefaultsSettingsStore.legacyStorageKey) == legacyData)

        // Subsequent changes to legacy domain do not override migrated primary settings.
        let overwrittenLegacy = PersistedAppSettings(
            parameters: SpatialParameters(pan: 0.9, width: 0.2, mode: .isolate, depth: 0.5)
        )
        legacyDefaults.set(
            try JSONEncoder().encode(overwrittenLegacy),
            forKey: UserDefaultsSettingsStore.legacyStorageKey
        )
        #expect(store.load() == legacySettings)
    }

    @Test(
        "UserDefaultsSettingsStore migrates from legacy storage key in the same domain and ignores corrupted legacy data"
    )
    func migratesFromSameDomainLegacyKeyAndHandlesCorruption() throws {
        let primarySuite = "io.github.shota-kamezawa.phaslit.tests.primary.\(UUID().uuidString)"
        let legacySuite = "io.github.shota-kamezawa.phaslit.tests.legacy.\(UUID().uuidString)"
        let primaryDefaults = try #require(UserDefaults(suiteName: primarySuite))
        let legacyDefaults = try #require(UserDefaults(suiteName: legacySuite))
        defer {
            primaryDefaults.removePersistentDomain(forName: primarySuite)
            legacyDefaults.removePersistentDomain(forName: legacySuite)
        }

        // Corrupted legacy data falls back cleanly to defaults without writing to primary key.
        legacyDefaults.set(Data("{broken".utf8), forKey: UserDefaultsSettingsStore.legacyStorageKey)
        let store = UserDefaultsSettingsStore(
            userDefaults: primaryDefaults,
            legacyUserDefaults: legacyDefaults
        )
        #expect(store.load() == PersistedAppSettings())
        #expect(primaryDefaults.object(forKey: UserDefaultsSettingsStore.defaultStorageKey) == nil)

        // Same-domain legacy key is migrated when primary key is absent.
        let sameDomainSettings = PersistedAppSettings(
            parameters: SpatialParameters(pan: 0.6, width: 0.25, mode: .isolate, depth: 0.9),
            visualizationMode: .curve1D
        )
        primaryDefaults.set(
            try JSONEncoder().encode(sameDomainSettings),
            forKey: UserDefaultsSettingsStore.legacyStorageKey
        )
        #expect(store.load() == sameDomainSettings)
        #expect(primaryDefaults.data(forKey: UserDefaultsSettingsStore.defaultStorageKey) != nil)

        // When primary key already exists but is corrupted, do not revert to legacy data.
        primaryDefaults.set(Data("corrupted".utf8), forKey: UserDefaultsSettingsStore.defaultStorageKey)
        #expect(store.load() == PersistedAppSettings())
    }

    @Test("PersistedAudioCaptureSource resolves by bundleID, prioritizes active output, and falls back to name")
    func persistedSourceResolution() {
        let musicIdle = AudioProcess(
            id: 101,
            pid: 5_001,
            bundleID: "com.apple.Music",
            name: "Music",
            isRunning: true,
            isRunningOutput: false
        )
        let musicPlaying = AudioProcess(
            id: 102,
            pid: 5_002,
            bundleID: "com.apple.Music",
            name: "Music",
            isRunning: true,
            isRunningOutput: true
        )
        let helper = AudioProcess(
            id: 201,
            pid: 6_001,
            bundleID: nil,
            name: "Custom Synth",
            isRunning: true,
            isRunningOutput: true
        )

        #expect(PersistedAudioCaptureSource.systemAudio.resolve(in: [musicIdle]) == .systemAudio)

        let musicSaved = PersistedAudioCaptureSource(source: .process(musicIdle))
        #expect(musicSaved == .process(bundleID: "com.apple.Music", name: "Music"))
        #expect(musicSaved.resolve(in: [musicIdle, musicPlaying, helper]) == .process(musicPlaying))

        // Name fallback when bundleID is absent or changed.
        let helperSaved = PersistedAudioCaptureSource(source: .process(helper))
        #expect(helperSaved.resolve(in: [musicIdle, helper]) == .process(helper))

        let missingSaved = PersistedAudioCaptureSource.process(bundleID: "com.example.Missing", name: "Missing")
        #expect(missingSaved.resolve(in: [musicPlaying, helper]) == nil)
    }

    @Test("SpatialPresetLibrary exposes built-in presets and enforces CRUD validation rules")
    func presetLibraryCRUDAndValidation() throws {
        var library = SpatialPresetLibrary()

        // Built-in presets cover expected essentials with unique IDs and names.
        let builtInNames = Set(library.builtInPresets.map(\.name))
        #expect(builtInNames.contains("Vocal Isolate"))
        #expect(builtInNames.contains("Vocal Cut"))
        #expect(builtInNames.contains("Left Guitar"))
        #expect(builtInNames.contains("Right Guitar"))
        #expect(builtInNames.contains("Flat"))
        #expect(library.builtInPresets.allSatisfy { $0.isBuiltIn && !$0.parameters.bypass })
        #expect(Set(library.builtInPresets.map(\.id)).count == library.builtInPresets.count)

        // Create user preset with trimmed name and normalized bypass=false.
        let customParams = SpatialParameters(
            pan: 0.45,
            width: 0.3,
            mode: .isolate,
            depth: 0.9,
            monoMonitor: false,
            bypass: true,
            hpfEnabled: true,
            hpfFrequencyHz: 220.0
        )
        let created = try library.addUserPreset(name: "  Lead Solo  ", parameters: customParams)
        #expect(created.name == "Lead Solo")
        #expect(!created.isBuiltIn)
        #expect(!created.parameters.bypass)
        #expect(created.parameters.pan == 0.45)
        #expect(library.userPresets == [created])

        // Validation errors on add.
        #expect(throws: PresetValidationError.emptyName) {
            try library.addUserPreset(name: "   ", parameters: customParams)
        }
        #expect(throws: PresetValidationError.nameTooLong(maxLength: SpatialPreset.maxNameLength)) {
            try library.addUserPreset(
                name: String(repeating: "a", count: SpatialPreset.maxNameLength + 1),
                parameters: customParams
            )
        }
        #expect(throws: PresetValidationError.duplicateName("lead solo")) {
            try library.addUserPreset(name: "lead solo", parameters: customParams)
        }
        #expect(throws: PresetValidationError.duplicateName("Vocal Isolate")) {
            try library.addUserPreset(name: "Vocal Isolate", parameters: customParams)
        }

        // Rename user preset (including self-rename with different casing).
        let renamedSame = try library.renameUserPreset(id: created.id, to: "LEAD SOLO")
        #expect(renamedSame.name == "LEAD SOLO")

        let renamed = try library.renameUserPreset(id: created.id, to: "  Solo Boost  ")
        #expect(renamed.name == "Solo Boost")
        #expect(library.preset(withID: created.id)?.name == "Solo Boost")

        // Overwrite parameters on user preset.
        let updatedParams = SpatialParameters(pan: -0.8, width: 0.5, mode: .cut, depth: 0.65, bypass: true)
        let overwritten = try library.updateUserPresetParameters(id: created.id, parameters: updatedParams)
        #expect(overwritten.parameters.pan == -0.8)
        #expect(overwritten.parameters.mode == .cut)
        #expect(!overwritten.parameters.bypass)

        // Built-in presets cannot be renamed, overwritten, or deleted.
        let builtInID = try #require(library.builtInPresets.first?.id)
        #expect(throws: PresetValidationError.builtInReadOnly) {
            try library.renameUserPreset(id: builtInID, to: "Hacked")
        }
        #expect(throws: PresetValidationError.builtInReadOnly) {
            try library.updateUserPresetParameters(id: builtInID, parameters: updatedParams)
        }
        #expect(throws: PresetValidationError.builtInReadOnly) {
            try library.deleteUserPreset(id: builtInID)
        }

        // Delete user preset & verify missing-ID errors.
        let deleted = try library.deleteUserPreset(id: created.id)
        #expect(deleted.id == created.id)
        #expect(library.userPresets.isEmpty)

        #expect(throws: PresetValidationError.presetNotFound) {
            try library.renameUserPreset(id: created.id, to: "Again")
        }
        #expect(throws: PresetValidationError.presetNotFound) {
            try library.deleteUserPreset(id: created.id)
        }
    }

    struct FFTPresetDecodeCase: Sendable, CustomTestStringConvertible {
        let label: String
        let json: String
        let expected: DSPFFTPreset

        var testDescription: String { label }
    }

    @Test(
        "PersistedAppSettings decodes missing, invalid, and valid fftPreset values accurately",
        arguments: [
            FFTPresetDecodeCase(
                label: "missing key -> standard", json: #"{"schemaVersion":1,"inputMode":"liveCapture"}"#,
                expected: .standard),
            FFTPresetDecodeCase(
                label: "invalid value -> standard", json: #"{"schemaVersion":1,"fftPreset":"ultraFast"}"#,
                expected: .standard),
            FFTPresetDecodeCase(
                label: "valid lowLatency -> lowLatency", json: #"{"schemaVersion":1,"fftPreset":"lowLatency"}"#,
                expected: .lowLatency),
        ]
    )
    func persistedFFTPresetBackwardCompatibility(testCase: FFTPresetDecodeCase) throws {
        // When
        let decoded = try JSONDecoder().decode(PersistedAppSettings.self, from: Data(testCase.json.utf8))

        // Then
        #expect(decoded.fftPreset == testCase.expected)
    }

    @Test("PersistedInputMonitorSettings decodes legacy payloads and sanitizes invalid values safely")
    func persistedInputMonitorBackwardCompatibilityAndSanitization() throws {
        // Legacy JSON without inputMonitor field falls back to safe defaults (collapsed, 128 samples, unity gain).
        let legacyJSON = Data(#"{"schemaVersion":1,"inputMode":"liveCapture"}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(PersistedAppSettings.self, from: legacyJSON)
        #expect(decodedLegacy.inputMonitor == PersistedInputMonitorSettings())
        #expect(decodedLegacy.inputMonitor.selectedInputDeviceUID == nil)
        #expect(decodedLegacy.inputMonitor.channelRouting == .ch1Mono)
        #expect(decodedLegacy.inputMonitor.gain == InputMonitorParameters.defaultGain)
        #expect(decodedLegacy.inputMonitor.bufferSize == .frames128)
        #expect(!decodedLegacy.inputMonitor.isExpanded)

        // Partially invalid inputMonitor values are sanitized cleanly.
        let corruptedJSON = Data(
            """
            {
                "schemaVersion": 1,
                "inputMonitor": {
                    "selectedInputDeviceUID": "   ",
                    "channelRouting": { "kind": "unknown" },
                    "gain": 99.0,
                    "bufferSize": 999,
                    "isExpanded": "not-a-bool"
                }
            }
            """.utf8
        )
        let decodedCorrupted = try JSONDecoder().decode(PersistedAppSettings.self, from: corruptedJSON)
        #expect(decodedCorrupted.inputMonitor.selectedInputDeviceUID == nil)
        #expect(decodedCorrupted.inputMonitor.channelRouting == .ch1Mono)
        #expect(decodedCorrupted.inputMonitor.gain == InputMonitorParameters.gainRange.upperBound)
        #expect(decodedCorrupted.inputMonitor.bufferSize == .default)
        #expect(!decodedCorrupted.inputMonitor.isExpanded)
    }

    @Test("PersistedAppSettings decodes legacy payloads without makeupGainDb as 0.0 dB and sanitizes invalid values")
    func persistedMakeupGainBackwardCompatibilityAndSanitization() throws {
        let legacyJSON = Data(
            """
            {
                "schemaVersion": 1,
                "parameters": {
                    "pan": 0.25,
                    "width": 0.4,
                    "mode": "isolate",
                    "depth": 0.9,
                    "monoMonitor": false,
                    "bypass": false,
                    "hpfEnabled": true,
                    "hpfFrequencyHz": 120.0,
                    "lpfEnabled": false,
                    "lpfFrequencyHz": 12000.0
                },
                "userPresets": [
                    {
                        "id": "user.legacy-gain",
                        "name": "Legacy Preset",
                        "parameters": {
                            "pan": -0.5,
                            "width": 0.35,
                            "mode": "isolate",
                            "depth": 1.0
                        },
                        "isBuiltIn": false
                    }
                ]
            }
            """.utf8
        )
        let decodedLegacy = try JSONDecoder().decode(PersistedAppSettings.self, from: legacyJSON)
        #expect(decodedLegacy.parameters.makeupGainDb == SpatialParameters.defaultMakeupGainDb)
        #expect(decodedLegacy.userPresets.first?.parameters.makeupGainDb == SpatialParameters.defaultMakeupGainDb)

        let outOfRangeJSON = Data(
            """
            {
                "schemaVersion": 1,
                "parameters": {
                    "makeupGainDb": 24.0
                },
                "userPresets": [
                    {
                        "id": "user.neg",
                        "name": "Negative Gain",
                        "parameters": { "makeupGainDb": -6.0 }
                    },
                    {
                        "id": "user.invalid-type",
                        "name": "Invalid Gain Type",
                        "parameters": { "makeupGainDb": "loud" }
                    }
                ]
            }
            """.utf8
        )
        let decodedSanitized = try JSONDecoder().decode(PersistedAppSettings.self, from: outOfRangeJSON)
        #expect(decodedSanitized.parameters.makeupGainDb == SpatialParameters.makeupGainRange.upperBound)
        #expect(decodedSanitized.userPresets.count == 2)
        #expect(decodedSanitized.userPresets[0].parameters.makeupGainDb == SpatialParameters.makeupGainRange.lowerBound)
        #expect(decodedSanitized.userPresets[1].parameters.makeupGainDb == SpatialParameters.defaultMakeupGainDb)
    }

    struct OutputDeviceUIDDecodeCase: Sendable, CustomTestStringConvertible {
        let label: String
        let json: String
        let expectedUID: String?

        var testDescription: String { label }
    }

    @Test(
        "PersistedAppSettings decodes legacy payloads without selectedOutputDeviceUID and sanitizes whitespace UIDs",
        arguments: [
            OutputDeviceUIDDecodeCase(
                label: "missing key -> nil", json: #"{"schemaVersion":1,"inputMode":"liveCapture"}"#, expectedUID: nil),
            OutputDeviceUIDDecodeCase(
                label: "whitespace only -> nil", json: #"{"schemaVersion":1,"selectedOutputDeviceUID":"   \n\t  "}"#,
                expectedUID: nil),
            OutputDeviceUIDDecodeCase(
                label: "trimmed UID preserved",
                json: #"{"schemaVersion":1,"selectedOutputDeviceUID":"  usb-dac-uid  "}"#,
                expectedUID: "usb-dac-uid"),
            OutputDeviceUIDDecodeCase(
                label: "non-string type -> nil", json: #"{"schemaVersion":1,"selectedOutputDeviceUID":12345}"#,
                expectedUID: nil),
        ]
    )
    func persistedSelectedOutputDeviceUIDBackwardCompatibilityAndSanitization(
        testCase: OutputDeviceUIDDecodeCase
    ) throws {
        // When
        let decoded = try JSONDecoder().decode(PersistedAppSettings.self, from: Data(testCase.json.utf8))

        // Then
        #expect(decoded.selectedOutputDeviceUID == testCase.expectedUID)
    }

    @Test("PersistedAppSettings initializer trims and normalizes selectedOutputDeviceUID")
    func persistedSelectedOutputDeviceUIDInitializerNormalization() {
        #expect(PersistedAppSettings(selectedOutputDeviceUID: "   ").selectedOutputDeviceUID == nil)
        #expect(PersistedAppSettings(selectedOutputDeviceUID: "  dac-1  ").selectedOutputDeviceUID == "dac-1")
    }

    @Test(
        "Built-in Space presets preserve space axis assignment",
        arguments: [
            "builtin.vocal-isolate",
            "builtin.vocal-cut",
            "builtin.left-guitar",
            "builtin.right-guitar",
            "builtin.bass-focus",
            "builtin.flat",
        ]
    )
    func builtInSpacePresetsPreserveSpaceAxis(presetID: String) throws {
        // Given
        let library = SpatialPresetLibrary()

        // When
        let preset = try #require(library.preset(withID: presetID))

        // Then
        #expect(preset.parameters.axis == .space)
    }

    @Test("Built-in Motion axis presets expose expected lead and backing parameters")
    func builtInPresetsAxisAssignmentAndParameters() throws {
        let library = SpatialPresetLibrary()

        let monoLead = try #require(library.preset(withID: "builtin.mono-lead-riff"))
        #expect(monoLead.name == "Mono Lead / Riff")
        #expect(monoLead.isBuiltIn)
        #expect(monoLead.parameters.axis == .motion)
        #expect(monoLead.parameters.mode == .isolate)
        #expect(abs(monoLead.parameters.pan - 0.68) < 1e-4)
        #expect(abs(monoLead.parameters.width - 0.68) < 1e-4)
        #expect(abs(monoLead.parameters.depth - 0.95) < 1e-4)
        #expect(monoLead.parameters.hpfEnabled)
        #expect(abs(monoLead.parameters.hpfFrequencyHz - 180.0) < 0.5)

        let monoBacking = try #require(library.preset(withID: "builtin.mono-backing"))
        #expect(monoBacking.name == "Mono Backing")
        #expect(monoBacking.isBuiltIn)
        #expect(monoBacking.parameters.axis == .motion)
        #expect(monoBacking.parameters.mode == .cut)
        #expect(abs(monoBacking.parameters.pan - 0.68) < 1e-4)
        #expect(abs(monoBacking.parameters.width - 0.72) < 1e-4)
        #expect(abs(monoBacking.parameters.depth - 0.95) < 1e-4)
        #expect(!monoBacking.parameters.hpfEnabled)
    }

    @Test("PersistedAppSettings round-trips Motion axis and decodes legacy payloads without axis as space")
    func persistedAxisRoundTripAndLegacyCompatibility() throws {
        let suiteName = "io.github.shota-kamezawa.phaslit.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UserDefaultsSettingsStore(userDefaults: defaults)
        let motionParams = SpatialParameters(
            pan: 0.68,
            width: 0.68,
            mode: .isolate,
            axis: .motion,
            depth: 0.95,
            hpfEnabled: true,
            hpfFrequencyHz: 180.0
        )
        let motionPreset = SpatialPreset(
            id: "user.motion-riff",
            name: "Custom Motion Riff",
            parameters: motionParams,
            isBuiltIn: false
        )
        let saved = PersistedAppSettings(
            parameters: motionParams,
            selectedPresetID: motionPreset.id,
            userPresets: [motionPreset]
        )
        store.save(saved)

        let loaded = store.load()
        #expect(loaded.parameters.axis == .motion)
        #expect(loaded.selectedPresetID == motionPreset.id)
        #expect(loaded.userPresets.first?.parameters.axis == .motion)

        // Legacy payload without axis key defaults to .space for both parameters and user presets.
        let legacyJSON = Data(
            """
            {
                "schemaVersion": 1,
                "parameters": {
                    "pan": 0.25,
                    "width": 0.4,
                    "mode": "isolate",
                    "depth": 0.9
                },
                "userPresets": [
                    {
                        "id": "user.legacy-space",
                        "name": "Legacy Space Preset",
                        "parameters": {
                            "pan": -0.5,
                            "width": 0.35,
                            "mode": "cut",
                            "depth": 1.0
                        },
                        "isBuiltIn": false
                    }
                ]
            }
            """.utf8
        )
        let decodedLegacy = try JSONDecoder().decode(PersistedAppSettings.self, from: legacyJSON)
        #expect(decodedLegacy.parameters.axis == .space)
        #expect(decodedLegacy.userPresets.first?.parameters.axis == .space)

        // Invalid axis value safely falls back to .space.
        let invalidAxisJSON = Data(#"{"schemaVersion":1,"parameters":{"axis":"invalidAxis"}}"#.utf8)
        let decodedInvalid = try JSONDecoder().decode(PersistedAppSettings.self, from: invalidAxisJSON)
        #expect(decodedInvalid.parameters.axis == .space)
    }

    @Test("PersistedAppSettings round-trips checkForUpdatesOnLaunch and defaults missing or invalid values to true")
    func persistedCheckForUpdatesOnLaunchRoundTripAndFallback() throws {
        let suiteName = "io.github.shota-kamezawa.phaslit.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UserDefaultsSettingsStore(userDefaults: defaults)
        #expect(store.load().checkForUpdatesOnLaunch)

        store.save(PersistedAppSettings(checkForUpdatesOnLaunch: false))
        #expect(!store.load().checkForUpdatesOnLaunch)

        // Legacy payload missing checkForUpdatesOnLaunch defaults to true.
        let missingJSON = Data(#"{"schemaVersion":1,"inputMode":"liveCapture"}"#.utf8)
        let decodedMissing = try JSONDecoder().decode(PersistedAppSettings.self, from: missingJSON)
        #expect(decodedMissing.checkForUpdatesOnLaunch)

        // Non-boolean payload falls back safely to true.
        let invalidJSON = Data(#"{"schemaVersion":1,"checkForUpdatesOnLaunch":"yes"}"#.utf8)
        let decodedInvalid = try JSONDecoder().decode(PersistedAppSettings.self, from: invalidJSON)
        #expect(decodedInvalid.checkForUpdatesOnLaunch)
    }
}
