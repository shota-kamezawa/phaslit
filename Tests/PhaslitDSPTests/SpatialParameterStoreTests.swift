import Foundation
import Testing

@testable import PhaslitDSP

@Suite("SpatialParameterStore Tests")
struct SpatialParameterStoreTests {
    @Test("Default parameters have valid initial values")
    func defaultParameters() {
        let params = SpatialParameters()
        #expect(params.pan == 0.0)
        #expect(params.width == SpatialParameters.defaultWidth)
        #expect(params.mode == .isolate)
        #expect(params.depth == 1.0)
        #expect(!params.monoMonitor)
        #expect(!params.bypass)
        #expect(!params.hpfEnabled)
        #expect(params.hpfFrequencyHz == SpatialParameters.defaultHPFFrequencyHz)
        #expect(!params.lpfEnabled)
        #expect(params.lpfFrequencyHz == SpatialParameters.defaultLPFFrequencyHz)
        #expect(params.makeupGainDb == SpatialParameters.defaultMakeupGainDb)
    }

    struct SanitizationCase: Sendable, CustomTestStringConvertible {
        let label: String
        let makeActual: @Sendable () -> SpatialParameters
        let expected: SpatialParameters

        var testDescription: String { label }
    }

    @Test(
        "Out-of-range and non-finite parameters are safely sanitized",
        arguments: [
            SanitizationCase(
                label: "below lower bounds clamp to minimum",
                makeActual: {
                    SpatialParameters(
                        pan: -5.0,
                        width: -1.0,
                        mode: .cut,
                        depth: -0.5,
                        hpfEnabled: true,
                        hpfFrequencyHz: 1.0,
                        lpfEnabled: true,
                        lpfFrequencyHz: -100.0,
                        makeupGainDb: -6.0
                    )
                },
                expected: SpatialParameters(
                    pan: SpatialParameters.panRange.lowerBound,
                    width: SpatialParameters.widthRange.lowerBound,
                    mode: .cut,
                    depth: SpatialParameters.depthRange.lowerBound,
                    hpfEnabled: true,
                    hpfFrequencyHz: SpatialParameters.frequencyRange.lowerBound,
                    lpfEnabled: true,
                    lpfFrequencyHz: SpatialParameters.frequencyRange.lowerBound,
                    makeupGainDb: SpatialParameters.makeupGainRange.lowerBound
                )
            ),
            SanitizationCase(
                label: "above upper bounds clamp to maximum",
                makeActual: {
                    SpatialParameters(
                        pan: 10.0,
                        width: 99.0,
                        mode: .isolate,
                        depth: 4.0,
                        hpfFrequencyHz: 48_000.0,
                        lpfFrequencyHz: 96_000.0,
                        makeupGainDb: 24.0
                    )
                },
                expected: SpatialParameters(
                    pan: SpatialParameters.panRange.upperBound,
                    width: SpatialParameters.widthRange.upperBound,
                    mode: .isolate,
                    depth: SpatialParameters.depthRange.upperBound,
                    hpfFrequencyHz: SpatialParameters.frequencyRange.upperBound,
                    lpfFrequencyHz: SpatialParameters.frequencyRange.upperBound,
                    makeupGainDb: SpatialParameters.makeupGainRange.upperBound
                )
            ),
            SanitizationCase(
                label: "non-finite inputs fall back to defaults",
                makeActual: {
                    SpatialParameters(
                        pan: .nan,
                        width: .infinity,
                        depth: -.infinity,
                        hpfFrequencyHz: .nan,
                        lpfFrequencyHz: .infinity,
                        makeupGainDb: .nan
                    )
                },
                expected: SpatialParameters(
                    pan: SpatialParameters.defaultPan,
                    width: SpatialParameters.defaultWidth,
                    depth: SpatialParameters.defaultDepth,
                    hpfFrequencyHz: SpatialParameters.defaultHPFFrequencyHz,
                    lpfFrequencyHz: SpatialParameters.defaultLPFFrequencyHz,
                    makeupGainDb: SpatialParameters.defaultMakeupGainDb
                )
            ),
        ]
    )
    func sanitizesOutOfRangeAndNonFiniteValues(testCase: SanitizationCase) {
        // When
        let actual = testCase.makeActual()

        // Then
        #expect(actual == testCase.expected)
    }

    @Test("Property setters sanitize out-of-range and non-finite mutations")
    func propertySettersSanitizeMutations() {
        // Given
        var mutated = SpatialParameters()

        // When
        mutated.pan = .infinity
        mutated.width = 0.0
        mutated.depth = 2.0
        mutated.hpfFrequencyHz = -.infinity
        mutated.lpfFrequencyHz = 30_000.0
        mutated.makeupGainDb = .infinity

        // Then
        #expect(mutated.pan == SpatialParameters.defaultPan)
        #expect(mutated.width == SpatialParameters.widthRange.lowerBound)
        #expect(mutated.depth == SpatialParameters.depthRange.upperBound)
        #expect(mutated.hpfFrequencyHz == SpatialParameters.defaultHPFFrequencyHz)
        #expect(mutated.lpfFrequencyHz == SpatialParameters.frequencyRange.upperBound)
        #expect(mutated.makeupGainDb == SpatialParameters.defaultMakeupGainDb)
    }

    struct StoreSampleCase: Sendable, CustomTestStringConvertible {
        let label: String
        let parameters: SpatialParameters

        var testDescription: String { label }
    }

    @Test(
        "Store and wait-free realtime load round-trip parameter snapshots accurately",
        arguments: [
            StoreSampleCase(
                label: "hard left narrow isolate dry",
                parameters: SpatialParameters(
                    pan: -1.0,
                    width: 0.05,
                    mode: .isolate,
                    depth: 0.0,
                    monoMonitor: false,
                    bypass: false,
                    hpfEnabled: false,
                    hpfFrequencyHz: 20.0,
                    lpfEnabled: false,
                    lpfFrequencyHz: 20_000.0,
                    makeupGainDb: 0.0
                )
            ),
            StoreSampleCase(
                label: "left-center cut mono HPF",
                parameters: SpatialParameters(
                    pan: -0.5,
                    width: 0.35,
                    mode: .cut,
                    depth: 0.5,
                    monoMonitor: true,
                    bypass: false,
                    hpfEnabled: true,
                    hpfFrequencyHz: 120.0,
                    lpfEnabled: false,
                    lpfFrequencyHz: 8_500.0,
                    makeupGainDb: 3.5
                )
            ),
            StoreSampleCase(
                label: "right-center wide isolate bypassed LPF",
                parameters: SpatialParameters(
                    pan: 0.25,
                    width: 1.25,
                    mode: .isolate,
                    depth: 0.75,
                    monoMonitor: false,
                    bypass: true,
                    hpfEnabled: false,
                    hpfFrequencyHz: 350.0,
                    lpfEnabled: true,
                    lpfFrequencyHz: 4_200.0,
                    makeupGainDb: 6.0
                )
            ),
            StoreSampleCase(
                label: "hard right full-width cut mono bypassed bandpass",
                parameters: SpatialParameters(
                    pan: 1.0,
                    width: 2.0,
                    mode: .cut,
                    depth: 1.0,
                    monoMonitor: true,
                    bypass: true,
                    hpfEnabled: true,
                    hpfFrequencyHz: 1_500.0,
                    lpfEnabled: true,
                    lpfFrequencyHz: 6_000.0,
                    makeupGainDb: 12.0
                )
            ),
        ]
    )
    func storeAndRealtimeLoadRoundTrip(testCase: StoreSampleCase) {
        // Given
        let store = SpatialParameterStore()

        // When
        store.store(testCase.parameters)

        // Then
        #expect(store.load() == testCase.parameters)
        #expect(store.tryLoadRealtime() == testCase.parameters)
    }

    @Test("Atomic update closure mutates fields and publishes to realtime reader")
    func storeUpdatePublishesMutations() {
        // Given
        let store = SpatialParameterStore()

        // When
        let updated = store.update { params in
            params.pan = -0.25
            params.mode = .isolate
            params.bypass = false
            params.hpfEnabled = true
            params.hpfFrequencyHz = 240.0
            params.lpfEnabled = true
            params.lpfFrequencyHz = 9_600.0
            params.makeupGainDb = 4.5
        }

        // Then
        #expect(updated.pan == -0.25)
        #expect(updated.mode == .isolate)
        #expect(!updated.bypass)
        #expect(updated.hpfEnabled)
        #expect(updated.hpfFrequencyHz == 240.0)
        #expect(updated.lpfEnabled)
        #expect(updated.lpfFrequencyHz == 9_600.0)
        #expect(updated.makeupGainDb == 4.5)
        #expect(store.tryLoadRealtime() == updated)
    }

    @Test("Concurrent writer and wait-free realtime reader never observe torn parameter snapshots")
    func concurrentAccessNeverTearsSnapshots() async {
        let profileA = SpatialParameters(
            pan: -0.75,
            width: 0.2,
            mode: .isolate,
            depth: 1.0,
            monoMonitor: false,
            bypass: false,
            hpfEnabled: true,
            hpfFrequencyHz: 180.0,
            lpfEnabled: false,
            lpfFrequencyHz: 16_000.0,
            makeupGainDb: 2.0
        )
        let profileB = SpatialParameters(
            pan: 0.75,
            width: 1.5,
            mode: .cut,
            depth: 0.25,
            monoMonitor: true,
            bypass: true,
            hpfEnabled: false,
            hpfFrequencyHz: 45.0,
            lpfEnabled: true,
            lpfFrequencyHz: 3_200.0,
            makeupGainDb: 9.5
        )

        let store = SpatialParameterStore(initial: profileA)
        let iterations = 40_000

        let writer = Task.detached(priority: .userInitiated) {
            for index in 0..<iterations {
                store.store(index.isMultiple(of: 2) ? profileA : profileB)
            }
            store.store(profileB)
        }

        let reader = Task.detached(priority: .high) { () -> (reads: Int, tornCount: Int) in
            var reads = 0
            var tornCount = 0
            for _ in 0..<(iterations * 2) {
                if let snapshot = store.tryLoadRealtime() {
                    reads += 1
                    if snapshot != profileA && snapshot != profileB {
                        tornCount += 1
                    }
                }
            }
            return (reads, tornCount)
        }

        await writer.value
        let result = await reader.value

        #expect(result.reads > 0)
        #expect(result.tornCount == 0)
        #expect(store.tryLoadRealtime() == profileB)
    }

    @Test("Codable round-trip preserves all SpatialParameters fields accurately")
    func codableRoundTrip() throws {
        let original = SpatialParameters(
            pan: -0.45,
            width: 0.6,
            mode: .cut,
            depth: 0.85,
            monoMonitor: true,
            bypass: true,
            hpfEnabled: true,
            hpfFrequencyHz: 180.0,
            lpfEnabled: true,
            lpfFrequencyHz: 7_500.0,
            makeupGainDb: 6.25
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(SpatialParameters.self, from: data)
        #expect(decoded == original)
    }

    @Test("Codable decoding sanitizes out-of-range, missing, invalid-type, and unknown-mode values safely")
    func codableDecodingSanitizesCorruptedPayloads() throws {
        let outOfRangeJSON = Data(
            """
            {
                "pan": 4.2,
                "width": -3.0,
                "mode": "unknown-mode",
                "depth": 2.5,
                "monoMonitor": true,
                "bypass": false,
                "hpfEnabled": true,
                "hpfFrequencyHz": 5.0,
                "lpfEnabled": true,
                "lpfFrequencyHz": 99000.0,
                "makeupGainDb": 18.0
            }
            """.utf8
        )
        let sanitized = try JSONDecoder().decode(SpatialParameters.self, from: outOfRangeJSON)
        #expect(sanitized.pan == SpatialParameters.panRange.upperBound)
        #expect(sanitized.width == SpatialParameters.widthRange.lowerBound)
        #expect(sanitized.mode == .isolate)
        #expect(sanitized.depth == SpatialParameters.depthRange.upperBound)
        #expect(sanitized.monoMonitor)
        #expect(!sanitized.bypass)
        #expect(sanitized.hpfEnabled)
        #expect(sanitized.hpfFrequencyHz == SpatialParameters.frequencyRange.lowerBound)
        #expect(sanitized.lpfEnabled)
        #expect(sanitized.lpfFrequencyHz == SpatialParameters.frequencyRange.upperBound)
        #expect(sanitized.makeupGainDb == SpatialParameters.makeupGainRange.upperBound)

        let legacyMissingMakeupGainJSON = Data(
            """
            {
                "pan": -0.2,
                "width": 0.4,
                "mode": "isolate",
                "depth": 1.0,
                "monoMonitor": false,
                "bypass": false,
                "hpfEnabled": false,
                "hpfFrequencyHz": 80.0,
                "lpfEnabled": false,
                "lpfFrequencyHz": 12000.0
            }
            """.utf8
        )
        let legacyDecoded = try JSONDecoder().decode(SpatialParameters.self, from: legacyMissingMakeupGainJSON)
        #expect(legacyDecoded.makeupGainDb == SpatialParameters.defaultMakeupGainDb)

        let partialAndCorruptTypesJSON = Data(
            """
            {
                "pan": "corrupted",
                "width": 1e308,
                "depth": 0.4,
                "monoMonitor": "yes",
                "hpfFrequencyHz": null,
                "makeupGainDb": "loud"
            }
            """.utf8
        )
        let recovered = try JSONDecoder().decode(SpatialParameters.self, from: partialAndCorruptTypesJSON)
        #expect(recovered.pan == SpatialParameters.defaultPan)
        #expect(recovered.width == SpatialParameters.defaultWidth)
        #expect(recovered.mode == .isolate)
        #expect(recovered.depth == 0.4)
        #expect(!recovered.monoMonitor)
        #expect(!recovered.bypass)
        #expect(!recovered.hpfEnabled)
        #expect(recovered.hpfFrequencyHz == SpatialParameters.defaultHPFFrequencyHz)
        #expect(!recovered.lpfEnabled)
        #expect(recovered.lpfFrequencyHz == SpatialParameters.defaultLPFFrequencyHz)
        #expect(recovered.makeupGainDb == SpatialParameters.defaultMakeupGainDb)
    }

    @Test("Preset normalization, application, and audio-setting matching ignore bypass cleanly")
    func presetHelpersPreserveBypass() {
        let active = SpatialParameters(
            pan: 0.0,
            width: 0.3,
            mode: .isolate,
            depth: 1.0,
            monoMonitor: false,
            bypass: true,
            hpfEnabled: true,
            hpfFrequencyHz: 150.0,
            lpfEnabled: false,
            lpfFrequencyHz: 12_000.0,
            makeupGainDb: 3.0
        )
        let normalized = active.normalizedForPreset
        #expect(!normalized.bypass)
        #expect(normalized.makeupGainDb == 3.0)
        #expect(active.matchesAudioSettings(of: normalized))

        let differentGain = SpatialParameters(
            pan: 0.0,
            width: 0.3,
            mode: .isolate,
            depth: 1.0,
            monoMonitor: false,
            bypass: true,
            hpfEnabled: true,
            hpfFrequencyHz: 150.0,
            lpfEnabled: false,
            lpfFrequencyHz: 12_000.0,
            makeupGainDb: 6.0
        )
        #expect(!active.matchesAudioSettings(of: differentGain))

        let presetParams = SpatialParameters(
            pan: -0.65,
            width: 0.4,
            mode: .cut,
            depth: 0.9,
            monoMonitor: true,
            bypass: false,
            hpfEnabled: true,
            hpfFrequencyHz: 200.0,
            lpfEnabled: true,
            lpfFrequencyHz: 5_000.0,
            makeupGainDb: 8.0
        )
        let applied = active.applyingPresetParameters(presetParams)
        #expect(applied.bypass)
        #expect(applied.pan == -0.65)
        #expect(applied.mode == .cut)
        #expect(applied.monoMonitor)
        #expect(applied.lpfEnabled)
        #expect(applied.makeupGainDb == 8.0)
        #expect(applied.matchesAudioSettings(of: presetParams))
        #expect(!active.matchesAudioSettings(of: presetParams))
    }
}
