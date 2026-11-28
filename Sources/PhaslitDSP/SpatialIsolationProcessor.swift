import Foundation

/// Real-time safe stereo spatial isolation / cutting processor operating in the STFT frequency domain.
///
/// For each frequency bin, estimates the effective spatial distance between the observed complex
/// stereo vector `(L, R)` and the target in-phase pan direction `(cos(theta), sin(theta))` by
/// decomposing `(L, R)` into its target-aligned projection and orthogonal complement. This jointly
/// accounts for both inter-channel amplitude ratio and inter-channel phase difference:
/// - In-phase panned sources map directly to their constant-power pan distance `|p_hat - pan|`.
/// - Out-of-phase (anti-phase side) components with equal L/R magnitude register maximal distance
///   from the center target (`pan == 0.0`), preventing side bleed into center isolation and
///   preserving stereo ambience during center cutting.
///
/// A smooth Gaussian soft mask is computed from the spatial distance and combined with `mode`,
/// `depth`, `monoMonitor`, and `bypass`. Parameters are polled wait-free at every STFT hop boundary
/// and smoothed via a 1-pole filter to prevent zipper and click artifacts.
public final class SpatialIsolationProcessor: StereoSpectralProcessor, @unchecked Sendable {
    public static let defaultSmoothingFactor: Float = 0.35

    private static let snapEpsilon: Float = 1e-5
    private static let silenceEnergyFloor: Float = 1e-20
    private static let ln2: Float = 0.6931471805599453
    private static let angleToPanScale: Float = 4.0 / Float.pi

    /// Shared wait-free parameter store bridged between UI/control threads and the audio thread.
    public let parameterStore: SpatialParameterStore

    /// Per-hop 1-pole smoothing coefficient in `(0.0, 1.0]`.
    ///
    /// Smaller values smooth transitions over more STFT hops; `1.0` applies updates immediately
    /// at the next STFT frame boundary.
    public let smoothingFactor: Float

    // Audio-thread-owned state (only primitive value types; zero allocations, zero locks, zero ARC).
    private var targetParameters: SpatialParameters
    private var smoothedPan: Float
    private var smoothedWidth: Float
    private var smoothedDepth: Float
    private var smoothedModeMix: Float
    private var smoothedMonoMix: Float
    private var smoothedBypassMix: Float

    /// Creates a new spatial isolation processor.
    ///
    /// - Parameters:
    ///   - parameters: Initial spatial processing parameters.
    ///   - smoothingFactor: Per-hop smoothing coefficient clamped to `[0.01, 1.0]`.
    public convenience init(
        parameters: SpatialParameters = SpatialParameters(),
        smoothingFactor: Float = SpatialIsolationProcessor.defaultSmoothingFactor
    ) {
        self.init(
            parameterStore: SpatialParameterStore(initial: parameters),
            smoothingFactor: smoothingFactor
        )
    }

    /// Creates a new spatial isolation processor backed by an existing `SpatialParameterStore`.
    public init(
        parameterStore: SpatialParameterStore,
        smoothingFactor: Float = SpatialIsolationProcessor.defaultSmoothingFactor
    ) {
        self.parameterStore = parameterStore
        let validAlpha = smoothingFactor.isFinite ? min(max(smoothingFactor, 0.01), 1.0) : Self.defaultSmoothingFactor
        self.smoothingFactor = validAlpha

        let initial = parameterStore.load()
        self.targetParameters = initial
        self.smoothedPan = initial.pan
        self.smoothedWidth = initial.width
        self.smoothedDepth = initial.depth
        self.smoothedModeMix = initial.mode == .cut ? 1.0 : 0.0
        self.smoothedMonoMix = initial.monoMonitor ? 1.0 : 0.0
        self.smoothedBypassMix = initial.bypass ? 1.0 : 0.0
    }

    /// Returns the most recently published parameters (for UI / control inspection).
    public var parameters: SpatialParameters {
        parameterStore.load()
    }

    /// Publishes updated spatial parameters for lock-free pickup on the next STFT frame.
    public func updateParameters(_ parameters: SpatialParameters) {
        parameterStore.store(parameters)
    }

    /// Atomically mutates and publishes spatial parameters from a non-real-time thread.
    @discardableResult
    public func updateParameters(_ transform: (inout SpatialParameters) -> Void) -> SpatialParameters {
        parameterStore.update(transform)
    }

    /// Snaps all internal parameter smoothers to the latest published target parameters.
    ///
    /// Intended to be called between playback sessions (e.g. from `StereoSTFTPipeline.reset()`).
    public func reset() {
        let latest = parameterStore.load()
        targetParameters = latest
        smoothedPan = latest.pan
        smoothedWidth = latest.width
        smoothedDepth = latest.depth
        smoothedModeMix = latest.mode == .cut ? 1.0 : 0.0
        smoothedMonoMix = latest.monoMonitor ? 1.0 : 0.0
        smoothedBypassMix = latest.bypass ? 1.0 : 0.0
    }

    /// Applies spatial soft masking, mono monitoring, and bypass crossfading in place on one STFT frame.
    ///
    /// Executes with zero heap allocations, zero locks, and zero ARC traffic.
    public func processSpectrum(_ spectrum: StereoSpectrumBuffers) {
        if let latest = parameterStore.tryLoadRealtime() {
            targetParameters = latest
        }

        let alpha = smoothingFactor
        smoothedPan = Self.smooth(current: smoothedPan, target: targetParameters.pan, alpha: alpha)
        smoothedWidth = Self.smooth(current: smoothedWidth, target: targetParameters.width, alpha: alpha)
        smoothedDepth = Self.smooth(current: smoothedDepth, target: targetParameters.depth, alpha: alpha)
        smoothedModeMix = Self.smooth(
            current: smoothedModeMix,
            target: targetParameters.mode == .cut ? 1.0 : 0.0,
            alpha: alpha
        )
        smoothedMonoMix = Self.smooth(
            current: smoothedMonoMix,
            target: targetParameters.monoMonitor ? 1.0 : 0.0,
            alpha: alpha
        )
        smoothedBypassMix = Self.smooth(
            current: smoothedBypassMix,
            target: targetParameters.bypass ? 1.0 : 0.0,
            alpha: alpha
        )

        // Exact passthrough fast path once fully bypassed or completely dry.
        if smoothedBypassMix >= 1.0 {
            return
        }
        if smoothedDepth <= 0.0 && smoothedMonoMix <= 0.0 {
            return
        }

        let targetTheta = (smoothedPan + 1.0) * (Float.pi * 0.25)
        let cosTheta = cos(targetTheta)
        let sinTheta = sin(targetTheta)

        let halfWidth = max(SpatialParameters.widthRange.lowerBound * 0.5, smoothedWidth * 0.5)
        let negGaussianCoeff = -Self.ln2 / (halfWidth * halfWidth)

        let depth = smoothedDepth
        let cutWeight = smoothedModeMix
        let isolateWeight = 1.0 - cutWeight
        let monoMix = smoothedMonoMix
        let halfMonoMix = monoMix * 0.5
        let bypassMix = smoothedBypassMix
        let activeMix = 1.0 - bypassMix

        let binCount = spectrum.binCount
        let leftReal = spectrum.leftReal
        let leftImag = spectrum.leftImag
        let rightReal = spectrum.rightReal
        let rightImag = spectrum.rightImag

        for bin in 0..<binCount {
            let lRe = leftReal[bin]
            let lIm = leftImag[bin]
            let rRe = rightReal[bin]
            let rIm = rightImag[bin]

            let totalEnergy = lRe * lRe + lIm * lIm + rRe * rRe + rIm * rIm
            guard totalEnergy > Self.silenceEnergyFloor else {
                continue
            }

            let gain: Float
            if depth > 0.0 {
                let projRe = cosTheta * lRe + sinTheta * rRe
                let projIm = cosTheta * lIm + sinTheta * rIm
                let orthRe = -sinTheta * lRe + cosTheta * rRe
                let orthIm = -sinTheta * lIm + cosTheta * rIm

                let projMag = sqrt(projRe * projRe + projIm * projIm)
                let orthMag = sqrt(orthRe * orthRe + orthIm * orthIm)

                let panDistance = atan2(orthMag, projMag) * Self.angleToPanScale
                let softMask = exp(negGaussianCoeff * panDistance * panDistance)

                let attenuation = isolateWeight * (1.0 - softMask) + cutWeight * softMask
                gain = 1.0 - depth * attenuation
            } else {
                gain = 1.0
            }

            var procLRe = lRe * gain
            var procLIm = lIm * gain
            var procRRe = rRe * gain
            var procRIm = rIm * gain

            if monoMix > 0.0 {
                let shiftRe = halfMonoMix * (procRRe - procLRe)
                let shiftIm = halfMonoMix * (procRIm - procLIm)
                procLRe += shiftRe
                procLIm += shiftIm
                procRRe -= shiftRe
                procRIm -= shiftIm
            }

            if bypassMix > 0.0 {
                leftReal[bin] = activeMix * procLRe + bypassMix * lRe
                leftImag[bin] = activeMix * procLIm + bypassMix * lIm
                rightReal[bin] = activeMix * procRRe + bypassMix * rRe
                rightImag[bin] = activeMix * procRIm + bypassMix * rIm
            } else {
                leftReal[bin] = procLRe
                leftImag[bin] = procLIm
                rightReal[bin] = procRRe
                rightImag[bin] = procRIm
            }
        }
    }

    @inline(__always)
    private static func smooth(current: Float, target: Float, alpha: Float) -> Float {
        let delta = target - current
        if abs(delta) <= snapEpsilon || alpha >= 1.0 {
            return target
        }
        return current + alpha * delta
    }
}
