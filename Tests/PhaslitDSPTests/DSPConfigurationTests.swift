import Foundation
import Testing

@testable import PhaslitDSP

@Suite("DSPConfiguration Tests")
struct DSPConfigurationTests {
    @Test("Default configuration uses 2048-point FFT with 75% overlap")
    func defaultConfiguration() {
        let config = DSPConfiguration()
        #expect(config.fftSize == 2048)
        #expect(config.hopSize == 512)
        #expect(config.binCount == 1025)
        #expect(config.overlapRatio == 0.75)
        #expect(config.isValid)
        #expect(config.supportsPerfectReconstruction)
        #expect(config.preset == .standard)
    }

    struct ConfigValidationCase: Sendable, CustomTestStringConvertible {
        let label: String
        let fftSize: Int
        let hopSize: Int
        let expected: Bool

        var testDescription: String { label }
    }

    @Test(
        "Invalid configurations are rejected",
        arguments: [
            ConfigValidationCase(
                label: "non-power-of-two FFT (1000/256)", fftSize: 1000, hopSize: 256, expected: false),
            ConfigValidationCase(label: "zero hopSize (2048/0)", fftSize: 2048, hopSize: 0, expected: false),
            ConfigValidationCase(label: "hopSize > fftSize (2048/4096)", fftSize: 2048, hopSize: 4096, expected: false),
        ]
    )
    func invalidConfigurations(testCase: ConfigValidationCase) {
        // When
        let config = DSPConfiguration(fftSize: testCase.fftSize, hopSize: testCase.hopSize)

        // Then
        #expect(config.isValid == testCase.expected)
    }

    @Test(
        "Perfect reconstruction validation enforces overlap and divisibility",
        arguments: [
            ConfigValidationCase(label: "2048/512 (75% overlap) -> valid", fftSize: 2048, hopSize: 512, expected: true),
            ConfigValidationCase(label: "1024/512 (50% overlap) -> valid", fftSize: 1024, hopSize: 512, expected: true),
            ConfigValidationCase(
                label: "1024/128 (87.5% overlap) -> valid", fftSize: 1024, hopSize: 128, expected: true),
            ConfigValidationCase(
                label: "2048/2048 (0% overlap) -> invalid", fftSize: 2048, hopSize: 2048, expected: false),
            ConfigValidationCase(
                label: "2048/300 (non-divisor) -> invalid", fftSize: 2048, hopSize: 300, expected: false),
            ConfigValidationCase(label: "2/1 (too small FFT) -> invalid", fftSize: 2, hopSize: 1, expected: false),
        ]
    )
    func perfectReconstructionValidation(testCase: ConfigValidationCase) {
        // When
        let config = DSPConfiguration(fftSize: testCase.fftSize, hopSize: testCase.hopSize)

        // Then
        #expect(config.supportsPerfectReconstruction == testCase.expected)
    }

    @Test(
        "Invalid sample rates yield 0 latency safely",
        arguments: [0.0, -48_000.0, Double.nan]
    )
    func invalidSampleRatesYieldZeroLatency(sampleRate: Double) {
        #expect(DSPFFTPreset.standard.latencySeconds(at: sampleRate) == 0)
    }

    @Test("DSPFFTPreset exposes standard and low-latency presets with accurate STFT latency")
    func fftPresetsAndLatency() throws {
        #expect(DSPFFTPreset.standard.fftSize == 2048)
        #expect(DSPFFTPreset.standard.hopSize == 512)
        #expect(DSPFFTPreset.standard.configuration == .standard)
        #expect(DSPFFTPreset.standard.configuration.overlapRatio == 0.75)
        #expect(DSPFFTPreset.standard.configuration.supportsPerfectReconstruction)

        #expect(DSPFFTPreset.lowLatency.fftSize == 1024)
        #expect(DSPFFTPreset.lowLatency.hopSize == 256)
        #expect(DSPFFTPreset.lowLatency.configuration == .lowLatency)
        #expect(DSPFFTPreset.lowLatency.configuration.overlapRatio == 0.75)
        #expect(DSPFFTPreset.lowLatency.configuration.supportsPerfectReconstruction)

        #expect(DSPConfiguration(preset: .lowLatency) == .lowLatency)
        #expect(DSPConfiguration.lowLatency.preset == .lowLatency)
        #expect(DSPConfiguration(fftSize: 4096, hopSize: 1024).preset == nil)

        // Latency delta between standard (2048) and low-latency (1024) @ 48 kHz is ~21.33 ms.
        let standard48k = DSPFFTPreset.standard.latencySeconds(at: 48_000)
        let low48k = DSPFFTPreset.lowLatency.latencySeconds(at: 48_000)
        #expect(abs(standard48k - (2048.0 / 48_000.0)) < 1e-9)
        #expect(abs(low48k - (1024.0 / 48_000.0)) < 1e-9)
        #expect(abs((standard48k - low48k) * 1_000.0 - 21.333_333) < 1e-3)

        // Codable round-trip.
        let encoded = try JSONEncoder().encode(DSPFFTPreset.lowLatency)
        let decoded = try JSONDecoder().decode(DSPFFTPreset.self, from: encoded)
        #expect(decoded == .lowLatency)
    }
}
