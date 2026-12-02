import Foundation

/// Supported STFT FFT / hop size presets balancing frequency resolution against latency.
///
/// Both presets maintain a 75% overlap (`hopSize == fftSize / 4`) for perfect-reconstruction
/// Hann overlap-add processing.
public enum DSPFFTPreset: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    /// Standard preset: 2048-point FFT, 512-sample hop (~42.7 ms STFT latency @ 48 kHz).
    case standard
    /// Low-latency preset: 1024-point FFT, 256-sample hop (~21.3 ms STFT latency @ 48 kHz).
    case lowLatency

    /// STFT FFT size in samples.
    public var fftSize: Int {
        switch self {
        case .standard:
            return DSPConfiguration.defaultFFTSize
        case .lowLatency:
            return 1024
        }
    }

    /// STFT hop size in samples (75% overlap).
    public var hopSize: Int {
        switch self {
        case .standard:
            return DSPConfiguration.defaultHopSize
        case .lowLatency:
            return 256
        }
    }

    /// Corresponding `DSPConfiguration`.
    public var configuration: DSPConfiguration {
        DSPConfiguration(fftSize: fftSize, hopSize: hopSize)
    }

    /// Algorithmic STFT / ISTFT latency in seconds at `sampleRate`.
    public func latencySeconds(at sampleRate: Double) -> Double {
        configuration.latencySeconds(at: sampleRate)
    }

    /// Matches an exact `DSPConfiguration` back to a known preset, if any.
    public init?(configuration: DSPConfiguration) {
        switch (configuration.fftSize, configuration.hopSize) {
        case (DSPFFTPreset.standard.fftSize, DSPFFTPreset.standard.hopSize):
            self = .standard
        case (DSPFFTPreset.lowLatency.fftSize, DSPFFTPreset.lowLatency.hopSize):
            self = .lowLatency
        default:
            return nil
        }
    }
}

/// Default STFT / DSP configuration parameters for Phaslit.
public struct DSPConfiguration: Sendable, Equatable {
    public static let defaultFFTSize = 2048
    public static let defaultHopSize = 512

    /// Standard 2048-point FFT / 512-sample hop preset (75% overlap).
    public static let standard = DSPFFTPreset.standard.configuration
    /// Low-latency 1024-point FFT / 256-sample hop preset (75% overlap).
    public static let lowLatency = DSPFFTPreset.lowLatency.configuration

    public let fftSize: Int
    public let hopSize: Int

    public init(
        fftSize: Int = DSPConfiguration.defaultFFTSize,
        hopSize: Int = DSPConfiguration.defaultHopSize
    ) {
        self.fftSize = fftSize
        self.hopSize = hopSize
    }

    public init(preset: DSPFFTPreset) {
        self.fftSize = preset.fftSize
        self.hopSize = preset.hopSize
    }

    /// Matching `DSPFFTPreset` when this configuration corresponds exactly to a built-in preset.
    public var preset: DSPFFTPreset? {
        DSPFFTPreset(configuration: self)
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

    /// Algorithmic STFT / ISTFT pipeline latency in seconds at `sampleRate`.
    public func latencySeconds(at sampleRate: Double) -> Double {
        guard fftSize > 0, sampleRate.isFinite, sampleRate > 0 else {
            return 0.0
        }
        return Double(fftSize) / sampleRate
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
