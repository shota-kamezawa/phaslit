import Foundation

/// Real-time safe stereo spatial isolation / cutting processor operating in the STFT frequency domain.
///
/// For each frequency bin, estimates temporally (EMA) and spectrally (3-bin neighborhood) smoothed
/// stereo covariance `(phiLL, phiRR, Re(phiLR))` and computes the in-phase coherence:
/// `gamma = clamp(max(0, Re(phiLR)) / (sqrt(phiLL * phiRR) + eps), 0, 1)`.
///
/// Each channel's energy is decomposed into an in-phase correlated component (at constant-power
/// estimated pan `p_c`) and independent uncorrelated left/right components (anchored at hard L = `-1.0`
/// and hard R = `+1.0`). Independent per-channel MMSE Wiener gains `(gL, gR)` are computed from the
/// Gaussian spatial soft masks and optional zero-phase 4th-order Butterworth band mask (HPF / LPF),
/// preserving clear separation for both single-panned sources and double-tracked hard-L/R sources
/// without musical noise.
///
/// Parameters are polled wait-free at every STFT hop boundary and smoothed via a 1-pole filter to
/// prevent zipper and click artifacts. All covariance buffers are pre-allocated at initialization so
/// `processSpectrum(_:)` executes with zero allocations, zero locks, and zero added latency.
public final class SpatialIsolationProcessor: StereoSpectralProcessor, @unchecked Sendable {
    public static let defaultSmoothingFactor: Float = 0.35
    public static let filterOrder: Int = 4

    private static let snapEpsilon: Float = 1e-5
    private static let silenceEnergyFloor: Float = 1e-20
    private static let ln2: Float = 0.6931471805599453

    /// Shared wait-free parameter store bridged between UI/control threads and the audio thread.
    public let parameterStore: SpatialParameterStore

    /// Optional lock-free spectrum analyzer updated with the pre-mask input spectrum each hop.
    public let spectrumAnalyzer: SpatialSpectrumAnalyzer?

    /// Per-hop 1-pole smoothing coefficient in `(0.0, 1.0]`.
    ///
    /// Smaller values smooth transitions over more STFT hops; `1.0` applies updates immediately
    /// at the next STFT frame boundary.
    public let smoothingFactor: Float

    // Pre-allocated real-time safe stereo covariance and temporal motion estimators.
    private let covarianceEstimator: StereoCovarianceEstimator
    private let motionEstimator: MotionAxisEstimator

    // Audio-thread-owned state (only primitive value types; zero allocations, zero locks, zero ARC).
    private var targetParameters: SpatialParameters
    private var smoothedPan: Float
    private var smoothedWidth: Float
    private var smoothedDepth: Float
    private var smoothedModeMix: Float
    private var smoothedMotionAxisMix: Float
    private var smoothedMonoMix: Float
    private var smoothedBypassMix: Float
    private var smoothedHPFMix: Float
    private var smoothedLPFMix: Float
    private var smoothedLogHPFFrequency: Float
    private var smoothedLogLPFFrequency: Float
    private var smoothedMakeupGain: Float

    /// Creates a new spatial isolation processor.
    ///
    /// - Parameters:
    ///   - parameters: Initial spatial processing parameters.
    ///   - smoothingFactor: Per-hop smoothing coefficient clamped to `[0.01, 1.0]`.
    ///   - spectrumAnalyzer: Optional real-time spectrum analyzer updated on every STFT hop.
    ///   - fftSize: Expected STFT FFT size used to pre-allocate covariance buffers.
    public convenience init(
        parameters: SpatialParameters = SpatialParameters(),
        smoothingFactor: Float = SpatialIsolationProcessor.defaultSmoothingFactor,
        spectrumAnalyzer: SpatialSpectrumAnalyzer? = nil,
        fftSize: Int = DSPConfiguration.defaultFFTSize
    ) {
        self.init(
            parameterStore: SpatialParameterStore(initial: parameters),
            smoothingFactor: smoothingFactor,
            spectrumAnalyzer: spectrumAnalyzer,
            fftSize: fftSize
        )
    }

    /// Creates a new spatial isolation processor backed by an existing `SpatialParameterStore`.
    public init(
        parameterStore: SpatialParameterStore,
        smoothingFactor: Float = SpatialIsolationProcessor.defaultSmoothingFactor,
        spectrumAnalyzer: SpatialSpectrumAnalyzer? = nil,
        fftSize: Int = DSPConfiguration.defaultFFTSize
    ) {
        self.parameterStore = parameterStore
        self.spectrumAnalyzer = spectrumAnalyzer
        let validAlpha = smoothingFactor.isFinite ? min(max(smoothingFactor, 0.01), 1.0) : Self.defaultSmoothingFactor
        self.smoothingFactor = validAlpha

        let validBinCount = max(4, fftSize) / 2 + 1
        self.covarianceEstimator = StereoCovarianceEstimator(maxBinCount: validBinCount)
        self.motionEstimator = MotionAxisEstimator(maxBinCount: validBinCount)

        let initial = parameterStore.load()
        self.targetParameters = initial
        self.smoothedPan = initial.pan
        self.smoothedWidth = initial.width
        self.smoothedDepth = initial.depth
        self.smoothedModeMix = initial.mode == .cut ? 1.0 : 0.0
        self.smoothedMotionAxisMix = initial.axis == .motion ? 1.0 : 0.0
        self.smoothedMonoMix = initial.monoMonitor ? 1.0 : 0.0
        self.smoothedBypassMix = initial.bypass ? 1.0 : 0.0
        self.smoothedHPFMix = initial.hpfEnabled ? 1.0 : 0.0
        self.smoothedLPFMix = initial.lpfEnabled ? 1.0 : 0.0
        self.smoothedLogHPFFrequency = log(initial.hpfFrequencyHz)
        self.smoothedLogLPFFrequency = log(initial.lpfFrequencyHz)
        self.smoothedMakeupGain = Self.linearGain(fromDb: initial.makeupGainDb)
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

    /// Snaps all internal parameter smoothers and clears smoothed covariance state.
    ///
    /// Intended to be called between playback sessions or from real-time reset paths (e.g.
    /// `StereoSTFTPipeline.reset()`). Executes with zero heap allocations, zero locks, and zero ARC
    /// traffic; if a concurrent writer is mid-update, retains the previously cached parameters.
    public func reset() {
        if let updated = parameterStore.tryLoadRealtime() {
            targetParameters = updated
        }
        let latest = targetParameters
        smoothedPan = latest.pan
        smoothedWidth = latest.width
        smoothedDepth = latest.depth
        smoothedModeMix = latest.mode == .cut ? 1.0 : 0.0
        smoothedMotionAxisMix = latest.axis == .motion ? 1.0 : 0.0
        smoothedMonoMix = latest.monoMonitor ? 1.0 : 0.0
        smoothedBypassMix = latest.bypass ? 1.0 : 0.0
        smoothedHPFMix = latest.hpfEnabled ? 1.0 : 0.0
        smoothedLPFMix = latest.lpfEnabled ? 1.0 : 0.0
        smoothedLogHPFFrequency = log(latest.hpfFrequencyHz)
        smoothedLogLPFFrequency = log(latest.lpfFrequencyHz)
        smoothedMakeupGain = Self.linearGain(fromDb: latest.makeupGainDb)
        covarianceEstimator.reset()
        motionEstimator.reset()
        spectrumAnalyzer?.reset()
    }

    /// Converts a non-negative makeup gain in decibels (`[0.0, 12.0]`) to a linear multiplier.
    @inline(__always)
    public static func linearGain(fromDb db: Float) -> Float {
        guard db.isFinite, db > 0.0 else {
            return 1.0
        }
        let clampedDb = min(db, SpatialParameters.makeupGainRange.upperBound)
        return pow(10.0, clampedDb / 20.0)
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

    /// Applies spatial soft masking, frequency band masking, mono monitoring, wet-path makeup gain,
    /// and bypass crossfading in place on one STFT frame.
    ///
    /// Executes with zero heap allocations, zero locks, and zero ARC traffic.
    public func processSpectrum(_ spectrum: StereoSpectrumBuffers) {
        if let latest = parameterStore.tryLoadRealtime() {
            targetParameters = latest
        }

        // Continuously track input stereo covariance and motion statistics so axis/bypass/depth
        // transitions engage seamlessly without cold-start artifacts.
        covarianceEstimator.update(from: spectrum)
        motionEstimator.update(from: spectrum)

        // Analyze the unmodified input spectrum so the 2D map reflects incoming audio even during bypass.
        spectrumAnalyzer?.analyze(
            spectrum,
            motionCoordinates: motionEstimator.coordinateBuffer,
            motionBinCount: motionEstimator.activeCount,
            axis: targetParameters.axis
        )

        let alpha = smoothingFactor
        smoothedPan = Self.smooth(current: smoothedPan, target: targetParameters.pan, alpha: alpha)
        smoothedWidth = Self.smooth(current: smoothedWidth, target: targetParameters.width, alpha: alpha)
        smoothedDepth = Self.smooth(current: smoothedDepth, target: targetParameters.depth, alpha: alpha)
        smoothedModeMix = Self.smooth(
            current: smoothedModeMix,
            target: targetParameters.mode == .cut ? 1.0 : 0.0,
            alpha: alpha
        )
        smoothedMotionAxisMix = Self.smooth(
            current: smoothedMotionAxisMix,
            target: targetParameters.axis == .motion ? 1.0 : 0.0,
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

        let targetMakeupGain = Self.linearGain(fromDb: targetParameters.makeupGainDb)
        smoothedMakeupGain = Self.smooth(current: smoothedMakeupGain, target: targetMakeupGain, alpha: alpha)

        // Exact passthrough fast path once fully bypassed or completely dry with unity makeup gain.
        if smoothedBypassMix >= 1.0 {
            return
        }
        if smoothedDepth <= 0.0 && smoothedMonoMix <= 0.0 && smoothedMakeupGain <= 1.0 {
            return
        }

        let targetPan = smoothedPan
        let halfWidth = max(SpatialParameters.widthRange.lowerBound * 0.5, smoothedWidth * 0.5)
        let negGaussianCoeff = -Self.ln2 / (halfWidth * halfWidth)

        let leftPanDist = -1.0 - targetPan
        let rightPanDist = 1.0 - targetPan
        let leftSpatialMask = exp(negGaussianCoeff * leftPanDist * leftPanDist)
        let rightSpatialMask = exp(negGaussianCoeff * rightPanDist * rightPanDist)

        let depth = smoothedDepth
        let cutWeight = smoothedModeMix
        let isolateWeight = 1.0 - cutWeight
        let motionWeight = smoothedMotionAxisMix
        let spaceWeight = 1.0 - motionWeight
        let monoMix = smoothedMonoMix
        let halfMonoMix = monoMix * 0.5
        let makeupGain = smoothedMakeupGain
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

        var bin = 0
        while bin < binCount {
            let lRe = leftReal[bin]
            let lIm = leftImag[bin]
            let rRe = rightReal[bin]
            let rIm = rightImag[bin]

            let totalEnergy = lRe * lRe + lIm * lIm + rRe * rRe + rIm * rIm
            guard totalEnergy > Self.silenceEnergyFloor else {
                bin &+= 1
                continue
            }

            let gainL: Float
            let gainR: Float
            if depth > 0.0 {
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

                var spaceGainL: Float = 0.0
                var spaceGainR: Float = 0.0
                if spaceWeight > 0.0 {
                    let (coherence, correlatedPan) = covarianceEstimator.decompose(
                        bin: bin,
                        binCount: binCount,
                        fallbackLeftReal: lRe,
                        fallbackLeftImag: lIm,
                        fallbackRightReal: rRe,
                        fallbackRightImag: rIm
                    )

                    let corrDist = correlatedPan - targetPan
                    let corrSpatialMask = exp(negGaussianCoeff * corrDist * corrDist)

                    let corrMask = corrSpatialMask * bandMask
                    let leftMask = leftSpatialMask * bandMask
                    let rightMask = rightSpatialMask * bandMask

                    let corrAttenuation = isolateWeight * (1.0 - corrMask) + cutWeight * corrMask
                    let leftAttenuation = isolateWeight * (1.0 - leftMask) + cutWeight * leftMask
                    let rightAttenuation = isolateWeight * (1.0 - rightMask) + cutWeight * rightMask

                    let hCorr = 1.0 - depth * corrAttenuation
                    let hLeft = 1.0 - depth * leftAttenuation
                    let hRight = 1.0 - depth * rightAttenuation

                    let uncorrelatedWeight = 1.0 - coherence
                    spaceGainL = coherence * hCorr + uncorrelatedWeight * hLeft
                    spaceGainR = coherence * hCorr + uncorrelatedWeight * hRight
                }

                var motionGain: Float = 0.0
                if motionWeight > 0.0 {
                    let motionCoord = motionEstimator.coordinate(at: bin)
                    let motionDist = motionCoord - targetPan
                    let motionSpatialMask = exp(negGaussianCoeff * motionDist * motionDist)
                    let motionMask = motionSpatialMask * bandMask
                    let motionAttenuation = isolateWeight * (1.0 - motionMask) + cutWeight * motionMask
                    motionGain = 1.0 - depth * motionAttenuation
                }

                gainL = spaceWeight * spaceGainL + motionWeight * motionGain
                gainR = spaceWeight * spaceGainR + motionWeight * motionGain
            } else {
                gainL = 1.0
                gainR = 1.0
            }

            var procLRe = lRe * gainL
            var procLIm = lIm * gainL
            var procRRe = rRe * gainR
            var procRIm = rIm * gainR

            if monoMix > 0.0 {
                let shiftRe = halfMonoMix * (procRRe - procLRe)
                let shiftIm = halfMonoMix * (procRIm - procLIm)
                procLRe += shiftRe
                procLIm += shiftIm
                procRRe -= shiftRe
                procRIm -= shiftIm
            }

            // Apply makeup gain strictly to the wet signal before bypass crossfading.
            if makeupGain != 1.0 {
                procLRe *= makeupGain
                procLIm *= makeupGain
                procRRe *= makeupGain
                procRIm *= makeupGain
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
            bin &+= 1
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
