import Foundation

/// Default STFT / DSP configuration parameters for Phaslit.
public struct DSPConfiguration: Sendable, Equatable {
    public static let defaultFFTSize = 2048
    public static let defaultHopSize = 512

    public let fftSize: Int
    public let hopSize: Int

    public init(
        fftSize: Int = DSPConfiguration.defaultFFTSize,
        hopSize: Int = DSPConfiguration.defaultHopSize
    ) {
        self.fftSize = fftSize
        self.hopSize = hopSize
    }

    /// Overlap ratio in the range [0.0, 1.0).
    public var overlapRatio: Double {
        guard fftSize > 0, hopSize > 0, hopSize <= fftSize else {
            return 0.0
        }
        return Double(fftSize - hopSize) / Double(fftSize)
    }

    /// Returns whether the configuration uses a valid power-of-two FFT size and positive hop size.
    public var isValid: Bool {
        fftSize >= 2
            && (fftSize & (fftSize - 1)) == 0
            && hopSize > 0
            && hopSize <= fftSize
    }
}
