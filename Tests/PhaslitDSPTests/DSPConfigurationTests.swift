import Testing
@testable import PhaslitDSP

@Suite("DSPConfiguration Tests")
struct DSPConfigurationTests {
    @Test("Default configuration uses 2048-point FFT with 75% overlap")
    func defaultConfiguration() {
        let config = DSPConfiguration()
        #expect(config.fftSize == 2048)
        #expect(config.hopSize == 512)
        #expect(config.overlapRatio == 0.75)
        #expect(config.isValid)
    }

    @Test("Invalid configurations are rejected")
    func invalidConfigurations() {
        #expect(!DSPConfiguration(fftSize: 1000, hopSize: 256).isValid)
        #expect(!DSPConfiguration(fftSize: 2048, hopSize: 0).isValid)
        #expect(!DSPConfiguration(fftSize: 2048, hopSize: 4096).isValid)
    }
}
