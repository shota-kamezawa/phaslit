import Foundation

/// Pre-allocated, real-time safe stereo STFT covariance tracker combining exponential temporal
/// smoothing (EMA) with 3-bin neighborhood frequency smoothing.
///
/// Tracks per-bin auto-powers (`phiLL`, `phiRR`) and in-phase cross-power (`Re(phiLR)`) so both
/// `SpatialIsolationProcessor` and `SpatialSpectrumAnalyzer` can consistently decompose stereo
/// energy into an in-phase correlated component (with estimated constant-power pan `p_c`) and
/// independent uncorrelated left/right components (anchored at hard L = `-1.0` and hard R = `+1.0`).
///
/// All buffers are allocated once during initialization so `update(from:)`, `decompose(...)`, and
/// `reset()` execute with zero heap allocations, zero locks, and zero ARC traffic on the audio thread.
internal final class StereoCovarianceEstimator: @unchecked Sendable {
    /// Default temporal EMA time constant in seconds (~65 ms, balancing variance reduction against attack tracking).
    static let defaultTimeConstantSeconds: Double = 0.065

    /// Minimum temporal smoothing window expressed in multiples of the STFT frame duration so larger
    /// FFT sizes maintain sufficient independent frame averaging.
    private static let minimumWindowDurationMultiplier: Double = 1.5

    /// Minimum pre-allocated bin capacity (covers up to 4096-point FFT without reallocation).
    static let minimumBinCapacity: Int = 2049

    private static let fallbackLambda: Float = 0.15
    private static let coherenceEpsilon: Float = 1e-20
    private static let covarianceSnapFloor: Float = 1e-24
    private static let angleToPanScale: Float = 4.0 / Float.pi

    /// Pre-allocated bin capacity.
    let capacity: Int

    /// Exponential temporal smoothing time constant in seconds.
    let timeConstantSeconds: Double

    private let phiLL: UnsafeMutablePointer<Float>
    private let phiRR: UnsafeMutablePointer<Float>
    private let phiLRReal: UnsafeMutablePointer<Float>

    private var cachedFFTSize: Int = 0
    private var cachedHopSize: Int = 0
    private var cachedSampleRate: Double = 0.0
    private var cachedLambda: Float = fallbackLambda
    private var activeBinCount: Int = 0

    /// Creates a covariance estimator with pre-allocated storage for at least `maxBinCount` bins.
    init(
        maxBinCount: Int = DSPConfiguration.defaultFFTSize / 2 + 1,
        timeConstantSeconds: Double = StereoCovarianceEstimator.defaultTimeConstantSeconds
    ) {
        let validCapacity = max(Self.minimumBinCapacity, max(1, maxBinCount))
        let validTimeConstant =
            (timeConstantSeconds.isFinite && timeConstantSeconds > 0.0)
            ? timeConstantSeconds
            : Self.defaultTimeConstantSeconds

        self.capacity = validCapacity
        self.timeConstantSeconds = validTimeConstant

        self.phiLL = UnsafeMutablePointer<Float>.allocate(capacity: validCapacity)
        self.phiRR = UnsafeMutablePointer<Float>.allocate(capacity: validCapacity)
        self.phiLRReal = UnsafeMutablePointer<Float>.allocate(capacity: validCapacity)

        self.phiLL.initialize(repeating: 0.0, count: validCapacity)
        self.phiRR.initialize(repeating: 0.0, count: validCapacity)
        self.phiLRReal.initialize(repeating: 0.0, count: validCapacity)
    }

    deinit {
        phiLL.deallocate()
        phiRR.deallocate()
        phiLRReal.deallocate()
    }

    /// Clears all smoothed covariance buffers to zero without allocating memory.
    func reset() {
        let byteCount = capacity * MemoryLayout<Float>.size
        memset(phiLL, 0, byteCount)
        memset(phiRR, 0, byteCount)
        memset(phiLRReal, 0, byteCount)
        activeBinCount = 0
    }

    /// Updates per-bin temporally smoothed stereo covariance (`phiLL`, `phiRR`, `Re(phiLR)`)
    /// from one unmodified STFT frame.
    func update(from spectrum: StereoSpectrumBuffers) {
        let count = min(max(0, spectrum.binCount), capacity)
        guard count > 0 else {
            return
        }

        if count < activeBinCount {
            let clearCount = activeBinCount - count
            let clearBytes = clearCount * MemoryLayout<Float>.size
            memset(phiLL.advanced(by: count), 0, clearBytes)
            memset(phiRR.advanced(by: count), 0, clearBytes)
            memset(phiLRReal.advanced(by: count), 0, clearBytes)
        }
        activeBinCount = count

        let lambda = resolveLambda(
            fftSize: spectrum.fftSize,
            hopSize: spectrum.hopSize,
            sampleRate: spectrum.sampleRate
        )
        let oneMinusLambda = 1.0 - lambda

        let leftReal = spectrum.leftReal
        let leftImag = spectrum.leftImag
        let rightReal = spectrum.rightReal
        let rightImag = spectrum.rightImag

        var bin = 0
        while bin < count {
            let lRe = leftReal[bin]
            let lIm = leftImag[bin]
            let rRe = rightReal[bin]
            let rIm = rightImag[bin]

            let eL = lRe * lRe + lIm * lIm
            let eR = rRe * rRe + rIm * rIm
            let cLR = lRe * rRe + lIm * rIm

            var nextLL = oneMinusLambda * phiLL[bin] + lambda * eL
            var nextRR = oneMinusLambda * phiRR[bin] + lambda * eR
            var nextLR = oneMinusLambda * phiLRReal[bin] + lambda * cLR

            if nextLL < Self.covarianceSnapFloor {
                nextLL = 0.0
            }
            if nextRR < Self.covarianceSnapFloor {
                nextRR = 0.0
            }
            if abs(nextLR) < Self.covarianceSnapFloor {
                nextLR = 0.0
            }

            phiLL[bin] = nextLL
            phiRR[bin] = nextRR
            phiLRReal[bin] = nextLR
            bin &+= 1
        }
    }

    /// Returns the 3-bin frequency-smoothed in-phase coherence `gamma` in `[0, 1]` and estimated
    /// correlated pan position `p_c` in `[-1, +1]` for `bin`.
    ///
    /// Falls back safely to the instantaneous bin values if `bin` exceeds pre-allocated `capacity`.
    @inline(__always)
    func decompose(
        bin: Int,
        binCount: Int,
        fallbackLeftReal lRe: Float,
        fallbackLeftImag lIm: Float,
        fallbackRightReal rRe: Float,
        fallbackRightImag rIm: Float
    ) -> (coherence: Float, correlatedPan: Float) {
        let clampedCount = min(binCount, capacity)
        if bin >= 0, bin < clampedCount {
            let prev = bin > 0 ? bin - 1 : 0
            let next = bin + 1 < clampedCount ? bin + 1 : clampedCount - 1

            let sLL = 0.25 * phiLL[prev] + 0.5 * phiLL[bin] + 0.25 * phiLL[next]
            let sRR = 0.25 * phiRR[prev] + 0.5 * phiRR[bin] + 0.25 * phiRR[next]
            let sLR = 0.25 * phiLRReal[prev] + 0.5 * phiLRReal[bin] + 0.25 * phiLRReal[next]

            return Self.computeCoherenceAndPan(phiLL: sLL, phiRR: sRR, phiLRReal: sLR)
        }

        let eL = lRe * lRe + lIm * lIm
        let eR = rRe * rRe + rIm * rIm
        let cLR = lRe * rRe + lIm * rIm
        return Self.computeCoherenceAndPan(phiLL: eL, phiRR: eR, phiLRReal: cLR)
    }

    @inline(__always)
    private static func computeCoherenceAndPan(
        phiLL: Float,
        phiRR: Float,
        phiLRReal: Float
    ) -> (coherence: Float, correlatedPan: Float) {
        let magL = sqrt(max(0.0, phiLL))
        let magR = sqrt(max(0.0, phiRR))
        let denom = magL * magR + coherenceEpsilon
        let posLR = max(0.0, phiLRReal)
        let coherence = min(max(posLR / denom, 0.0), 1.0)

        let correlatedPan: Float
        if magL + magR > 0.0 {
            correlatedPan = atan2(magR, magL) * angleToPanScale - 1.0
        } else {
            correlatedPan = 0.0
        }
        return (coherence, correlatedPan)
    }

    @inline(__always)
    private func resolveLambda(fftSize: Int, hopSize: Int, sampleRate: Double) -> Float {
        if fftSize == cachedFFTSize && hopSize == cachedHopSize && sampleRate == cachedSampleRate {
            return cachedLambda
        }
        cachedFFTSize = fftSize
        cachedHopSize = hopSize
        cachedSampleRate = sampleRate
        guard hopSize > 0, sampleRate.isFinite, sampleRate > 0.0 else {
            cachedLambda = Self.fallbackLambda
            return cachedLambda
        }
        let hopDuration = Double(hopSize) / sampleRate
        let windowDuration = fftSize > 0 ? Double(fftSize) / sampleRate : 0.0
        let effectiveTimeConstant = max(
            timeConstantSeconds,
            Self.minimumWindowDurationMultiplier * windowDuration
        )
        let rawLambda = 1.0 - exp(-hopDuration / effectiveTimeConstant)
        cachedLambda = Float(min(max(rawLambda, 0.01), 1.0))
        return cachedLambda
    }
}
