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

    /// Number of non-redundant complex frequency bins (DC through Nyquist).
    public var binCount: Int {
        fftSize / 2 + 1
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

    /// Returns whether the configuration satisfies perfect-reconstruction overlap-add requirements
    /// for windowed STFT / ISTFT processing (`fftSize >= 4`, power of two, `hopSize <= fftSize / 2`,
    /// and `fftSize` evenly divisible by `hopSize`).
    public var supportsPerfectReconstruction: Bool {
        isValid
            && fftSize >= 4
            && hopSize <= fftSize / 2
            && fftSize.isMultiple(of: hopSize)
    }
}
