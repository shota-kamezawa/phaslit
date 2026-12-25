import Foundation

/// Zero-latency, real-time safe stereo-linked peak limiter for time-domain clip protection.
///
/// Guarantees that output samples never exceed `±ceiling` (default `1.0`, i.e., 0 dBFS) while
/// remaining bit-exact transparent for signals at or below the ceiling. When an over-threshold
/// peak occurs, gain drops instantaneously (`attack = 0` samples, zero added latency) using the
/// linked stereo peak so panning remains undisturbed, then recovers smoothly via a 1-pole
/// exponential release envelope.
///
/// Executes with zero heap allocations, zero locks, and zero Swift ARC traffic.
public struct StereoClipProtector: Sendable {
    public static let defaultCeiling: Float = 1.0
    public static let defaultReleaseSeconds: Double = 0.050

    /// Maximum allowed absolute sample amplitude (`0 dBFS == 1.0`).
    public let ceiling: Float

    /// Exponential release time constant in seconds.
    public let releaseSeconds: Double

    /// Per-sample 1-pole release coefficient derived from `releaseSeconds` and `sampleRate`.
    private let releaseCoeff: Double

    /// Current stereo-linked linear gain envelope tracked in `Double` to avoid FP32 release stalling.
    private var currentGain: Double = 1.0

    /// Current stereo-linked linear gain envelope in `(0.0, 1.0]`.
    public var envelopeGain: Float {
        Float(currentGain)
    }

    private static let snapThreshold: Double = 1e-6

    public init(
        sampleRate: Double = StereoSTFTPipeline.defaultSampleRate,
        ceiling: Float = StereoClipProtector.defaultCeiling,
        releaseSeconds: Double = StereoClipProtector.defaultReleaseSeconds
    ) {
        let validCeiling = (ceiling.isFinite && ceiling > 0.0) ? ceiling : Self.defaultCeiling
        let validSampleRate =
            (sampleRate.isFinite && sampleRate > 0.0)
            ? sampleRate
            : StereoSTFTPipeline.defaultSampleRate
        let validRelease =
            (releaseSeconds.isFinite && releaseSeconds > 0.0)
            ? releaseSeconds
            : Self.defaultReleaseSeconds

        self.ceiling = validCeiling
        self.releaseSeconds = validRelease
        self.releaseCoeff = 1.0 - exp(-1.0 / (validRelease * validSampleRate))
    }

    /// Resets the gain envelope back to unity (`1.0`).
    @inline(__always)
    public mutating func reset() {
        currentGain = 1.0
    }

    /// Applies zero-latency stereo-linked clip protection in place to `frameCount` planar frames.
    ///
    /// Samples with `|x| <= ceiling` are left bit-exact untouched whenever the limiter is idle.
    /// Non-finite samples (`NaN`, `±inf`) are sanitized to `0.0` before limiting.
    @inline(__always)
    public mutating func process(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard frameCount > 0 else {
            return
        }

        let limit = Double(ceiling)
        let coeff = releaseCoeff
        var env = currentGain

        var index = 0
        while index < frameCount {
            var l = left[index]
            var r = right[index]

            if !l.isFinite {
                l = 0.0
                left[index] = 0.0
            }
            if !r.isFinite {
                r = 0.0
                right[index] = 0.0
            }

            let absL = abs(l)
            let absR = abs(r)
            let peak = Double(absL >= absR ? absL : absR)

            let targetGain: Double
            if peak > limit {
                targetGain = limit / peak
            } else {
                targetGain = 1.0
            }

            if targetGain < env {
                // Instant attack: zero added latency, guaranteed <= ceiling.
                env = targetGain
            } else if env < 1.0 {
                let next = env + coeff * (targetGain - env)
                env = (targetGain >= 1.0 && (1.0 - next) <= Self.snapThreshold) ? 1.0 : next
            }

            if env < 1.0 {
                let outL = Float(Double(l) * env)
                let outR = Float(Double(r) * env)
                left[index] = min(max(outL, -ceiling), ceiling)
                right[index] = min(max(outR, -ceiling), ceiling)
            }
            index &+= 1
        }

        currentGain = env
    }
}
