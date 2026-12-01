import Foundation

/// Unpacked stereo complex spectrum for a single STFT frame.
///
/// Each channel holds `binCount == fftSize / 2 + 1` frequency bins covering DC (`0`) through
/// Nyquist (`fftSize / 2`) in standard DFT scaling.
///
/// The imaginary components at DC (`0`) and Nyquist (`binCount - 1`) are guaranteed to be `0`
/// on entry and are ignored when repacking for the inverse FFT.
public struct StereoSpectrumBuffers {
    /// Number of complex bins per channel (`fftSize / 2 + 1`).
    public let binCount: Int
    /// FFT window size in samples.
    public let fftSize: Int
    /// Hop size in samples.
    public let hopSize: Int
    /// Audio sample rate in Hz.
    public let sampleRate: Double
    /// Real components for the left channel (`binCount` elements).
    public let leftReal: UnsafeMutablePointer<Float>
    /// Imaginary components for the left channel (`binCount` elements).
    public let leftImag: UnsafeMutablePointer<Float>
    /// Real components for the right channel (`binCount` elements).
    public let rightReal: UnsafeMutablePointer<Float>
    /// Imaginary components for the right channel (`binCount` elements).
    public let rightImag: UnsafeMutablePointer<Float>

    public init(
        binCount: Int,
        fftSize: Int,
        hopSize: Int,
        sampleRate: Double = StereoSTFTPipeline.defaultSampleRate,
        leftReal: UnsafeMutablePointer<Float>,
        leftImag: UnsafeMutablePointer<Float>,
        rightReal: UnsafeMutablePointer<Float>,
        rightImag: UnsafeMutablePointer<Float>
    ) {
        self.binCount = binCount
        self.fftSize = fftSize
        self.hopSize = hopSize
        self.sampleRate = sampleRate
        self.leftReal = leftReal
        self.leftImag = leftImag
        self.rightReal = rightReal
        self.rightImag = rightImag
    }
}

/// Real-time safe hook for in-place frequency-domain stereo processing inside `StereoSTFTPipeline`.
///
/// Implementations are invoked on the real-time audio thread for every STFT hop and MUST NOT
/// allocate heap memory, acquire locks, perform I/O, or block.
public protocol StereoSpectralProcessor: AnyObject, Sendable {
    /// Modifies one stereo STFT frame's complex spectrum in place.
    func processSpectrum(_ spectrum: StereoSpectrumBuffers)

    /// Resets any internal smoothing or temporal state between playback sessions.
    func reset()
}

extension StereoSpectralProcessor {
    public func reset() {}
}

/// No-op spectral processor that passes the complex spectrum through unmodified.
public final class PassthroughSpectralProcessor: StereoSpectralProcessor {
    public init() {}

    public func processSpectrum(_ spectrum: StereoSpectrumBuffers) {}
}
