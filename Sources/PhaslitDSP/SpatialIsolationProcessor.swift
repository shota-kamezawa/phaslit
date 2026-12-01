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
/// A smooth Gaussian soft mask is computed from the spatial distance and combined with the
/// optional zero-phase 4th-order Butterworth band mask (HPF / LPF), `mode`, `depth`, `monoMonitor`,
/// and `bypass`. Parameters are polled wait-free at every STFT hop boundary and smoothed via a
/// 1-pole filter to prevent zipper and click artifacts.
public final class SpatialIsolationProcessor: StereoSpectralProcessor, @unchecked Sendable {
    public static let defaultSmoothingFactor: Float = 0.35
    public static let filterOrder: Int = 4

    private static let snapEpsilon: Float = 1e-5
    private static let silenceEnergyFloor: Float = 1e-20
    private static let ln2: Float = 0.6931471805599453
    private static let angleToPanScale: Float = 4.0 / Float.pi

    /// Shared wait-free parameter store bridged between UI/control threads and the audio thread.
    public let parameterStore: SpatialParameterStore

    /// Optional lock-free spectrum analyzer updated with the pre-mask input spectrum each hop.
    public let spectrumAnalyzer: SpatialSpectrumAnalyzer?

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
    private var smoothedHPFMix: Float
    private var smoothedLPFMix: Float
    private var smoothedLogHPFFrequency: Float
    private var smoothedLogLPFFrequency: Float

    /// Creates a new spatial isolation processor.
    ///
    /// - Parameters:
    ///   - parameters: Initial spatial processing parameters.
    ///   - smoothingFactor: Per-hop smoothing coefficient clamped to `[0.01, 1.0]`.
    ///   - spectrumAnalyzer: Optional real-time spectrum analyzer updated on every STFT hop.
    public convenience init(
        parameters: SpatialParameters = SpatialParameters(),
        smoothingFactor: Float = SpatialIsolationProcessor.defaultSmoothingFactor,
        spectrumAnalyzer: SpatialSpectrumAnalyzer? = nil
    ) {
        self.init(
            parameterStore: SpatialParameterStore(initial: parameters),
            smoothingFactor: smoothingFactor,
            spectrumAnalyzer: spectrumAnalyzer
        )
    }

    /// Creates a new spatial isolation processor backed by an existing `SpatialParameterStore`.
    public init(
        parameterStore: SpatialParameterStore,
        smoothingFactor: Float = SpatialIsolationProcessor.defaultSmoothingFactor,
        spectrumAnalyzer: SpatialSpectrumAnalyzer? = nil
    ) {
        self.parameterStore = parameterStore
        self.spectrumAnalyzer = spectrumAnalyzer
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
        self.smoothedHPFMix = initial.hpfEnabled ? 1.0 : 0.0
        self.smoothedLPFMix = initial.lpfEnabled ? 1.0 : 0.0
        self.smoothedLogHPFFrequency = log(initial.hpfFrequencyHz)
        self.smoothedLogLPFFrequency = log(initial.lpfFrequencyHz)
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
        smoothedHPFMix = latest.hpfEnabled ? 1.0 : 0.0
        smoothedLPFMix = latest.lpfEnabled ? 1.0 : 0.0
        smoothedLogHPFFrequency = log(latest.hpfFrequencyHz)
        smoothedLogLPFFrequency = log(latest.lpfFrequencyHz)
        spectrumAnalyzer?.reset()
    }

    /// Evaluates the zero-phase 4th-order Butterworth high-pass magnitude response (24 dB/oct).
    @inline(__always)
    public static func highPassGain(at frequencyHz: Float, cutoffHz: Float) -> Float {
        guard frequencyHz.isFinite, cutoffHz.isFinite, frequencyHz > 0.0, cutoffHz > 0.0 else {
            return 0.0
        }
        if frequencyHz >= cutoffHz {
            let r = cutoffHz / frequencyHz
            let r2 = r * r
            let r4 = r2 * r2
            let r8 = r4 * r4
            return 1.0 / sqrt(1.0 + r8)
        } else {
            let r = frequencyHz / cutoffHz
            let r2 = r * r
            let r4 = r2 * r2
            return r4 / sqrt(1.0 + r4 * r4)
        }
    }

    /// Evaluates the zero-phase 4th-order Butterworth low-pass magnitude response (24 dB/oct).
    @inline(__always)
    public static func lowPassGain(at frequencyHz: Float, cutoffHz: Float) -> Float {
        guard cutoffHz.isFinite, cutoffHz > 0.0 else {
            return 0.0
        }
        guard frequencyHz.isFinite else {
            return 0.0
        }
        if frequencyHz <= 0.0 {
            return 1.0
        }
        if frequencyHz <= cutoffHz {
            let r = frequencyHz / cutoffHz
            let r2 = r * r
            let r4 = r2 * r2
            let r8 = r4 * r4
            return 1.0 / sqrt(1.0 + r8)
        } else {
            let r = cutoffHz / frequencyHz
            let r2 = r * r
            let r4 = r2 * r2
            return r4 / sqrt(1.0 + r4 * r4)
        }
    }

    /// Evaluates the combined HPF / LPF passband gain for `parameters` at `frequencyHz`.
    @inline(__always)
    public static func bandMaskGain(at frequencyHz: Float, parameters: SpatialParameters) -> Float {
        var gain: Float = 1.0
        if parameters.hpfEnabled {
            gain *= highPassGain(at: frequencyHz, cutoffHz: parameters.hpfFrequencyHz)
        }
        if parameters.lpfEnabled {
            gain *= lowPassGain(at: frequencyHz, cutoffHz: parameters.lpfFrequencyHz)
        }
        return gain
    }

    /// Applies spatial soft masking, frequency band masking, mono monitoring, and bypass crossfading
    /// in place on one STFT frame.
    ///
    /// Executes with zero heap allocations, zero locks, and zero ARC traffic.
    public func processSpectrum(_ spectrum: StereoSpectrumBuffers) {
        if let latest = parameterStore.tryLoadRealtime() {
            targetParameters = latest
        }

        // Analyze the unmodified input spectrum so the 2D map reflects incoming audio even during bypass.
        spectrumAnalyzer?.analyze(spectrum)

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

        let targetLogHPF = log(targetParameters.hpfFrequencyHz)
        if smoothedHPFMix <= 0.0 {
            smoothedLogHPFFrequency = targetLogHPF
        } else {
            smoothedLogHPFFrequency = Self.smooth(
                current: smoothedLogHPFFrequency,
                target: targetLogHPF,
                alpha: alpha
            )
        }
        smoothedHPFMix = Self.smooth(
            current: smoothedHPFMix,
            target: targetParameters.hpfEnabled ? 1.0 : 0.0,
            alpha: alpha
        )

        let targetLogLPF = log(targetParameters.lpfFrequencyHz)
        if smoothedLPFMix <= 0.0 {
            smoothedLogLPFFrequency = targetLogLPF
        } else {
            smoothedLogLPFFrequency = Self.smooth(
                current: smoothedLogLPFFrequency,
                target: targetLogLPF,
                alpha: alpha
            )
        }
        smoothedLPFMix = Self.smooth(
            current: smoothedLPFMix,
            target: targetParameters.lpfEnabled ? 1.0 : 0.0,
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

        let hpfMix = smoothedHPFMix
        let lpfMix = smoothedLPFMix
        let hpfCutoffHz: Float = hpfMix > 0.0 ? exp(smoothedLogHPFFrequency) : 0.0
        let lpfCutoffHz: Float = lpfMix > 0.0 ? exp(smoothedLogLPFFrequency) : 0.0
        let binFrequencyStepHz: Float
        if (hpfMix > 0.0 || lpfMix > 0.0) && spectrum.fftSize > 0
            && spectrum.sampleRate.isFinite && spectrum.sampleRate > 0.0
        {
            binFrequencyStepHz = Float(spectrum.sampleRate / Double(spectrum.fftSize))
        } else {
            binFrequencyStepHz = 0.0
        }
        let hasActiveBandFilter = (hpfMix > 0.0 || lpfMix > 0.0) && binFrequencyStepHz > 0.0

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
                let spatialSoftMask = exp(negGaussianCoeff * panDistance * panDistance)

                let bandMask: Float
                if hasActiveBandFilter {
                    let freqHz = Float(bin) * binFrequencyStepHz
                    var combinedBand: Float = 1.0
                    if hpfMix > 0.0 {
                        let hpfRaw = Self.highPassGain(at: freqHz, cutoffHz: hpfCutoffHz)
                        combinedBand *= 1.0 - hpfMix * (1.0 - hpfRaw)
                    }
                    if lpfMix > 0.0 {
                        let lpfRaw = Self.lowPassGain(at: freqHz, cutoffHz: lpfCutoffHz)
                        combinedBand *= 1.0 - lpfMix * (1.0 - lpfRaw)
                    }
                    bandMask = combinedBand
                } else {
                    bandMask = 1.0
                }

                let combinedMask = spatialSoftMask * bandMask
                let attenuation = isolateWeight * (1.0 - combinedMask) + cutWeight * combinedMask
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
