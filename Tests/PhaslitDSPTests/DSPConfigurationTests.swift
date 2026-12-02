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

    @Test("Invalid configurations are rejected")
    func invalidConfigurations() {
        #expect(!DSPConfiguration(fftSize: 1000, hopSize: 256).isValid)
        #expect(!DSPConfiguration(fftSize: 2048, hopSize: 0).isValid)
        #expect(!DSPConfiguration(fftSize: 2048, hopSize: 4096).isValid)
    }

    @Test("Perfect reconstruction validation enforces overlap and divisibility")
    func perfectReconstructionValidation() {
        #expect(DSPConfiguration(fftSize: 2048, hopSize: 512).supportsPerfectReconstruction)
        #expect(DSPConfiguration(fftSize: 1024, hopSize: 512).supportsPerfectReconstruction)
        #expect(DSPConfiguration(fftSize: 1024, hopSize: 128).supportsPerfectReconstruction)
        #expect(!DSPConfiguration(fftSize: 2048, hopSize: 2048).supportsPerfectReconstruction)
        #expect(!DSPConfiguration(fftSize: 2048, hopSize: 300).supportsPerfectReconstruction)
        #expect(!DSPConfiguration(fftSize: 2, hopSize: 1).supportsPerfectReconstruction)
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

        // Invalid sample rates yield 0 latency safely.
        #expect(DSPFFTPreset.standard.latencySeconds(at: 0) == 0)
        #expect(DSPFFTPreset.standard.latencySeconds(at: -48_000) == 0)
        #expect(DSPFFTPreset.standard.latencySeconds(at: .nan) == 0)

        // Codable round-trip.
        let encoded = try JSONEncoder().encode(DSPFFTPreset.lowLatency)
        let decoded = try JSONDecoder().decode(DSPFFTPreset.self, from: encoded)
        #expect(decoded == .lowLatency)
    }
}
