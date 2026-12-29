import Foundation

/// Real-time safe stereo STFT analyzer that aggregates complex bin energies into a 2D
/// pan-by-logarithmic-frequency grid and publishes frames lock-free into a `SpatialSpectrumBuffer`.
///
/// Uses the same temporally (EMA) and spectrally (3-bin neighborhood) smoothed stereo covariance
/// and in-phase coherence decomposition as `SpatialIsolationProcessor` so correlated panned sources
/// appear at their estimated pan column while independent L/R components (such as double-tracked
/// hard-L/R instruments and stereo ambience) map cleanly to the left and right edges.
public final class SpatialSpectrumAnalyzer: @unchecked Sendable {
    public static let defaultAttackFactor: Float = 0.65
    public static let defaultReleaseFactor: Float = 0.18

    private static let silenceEnergyFloor: Float = 1e-20
    private static let powerSnapFloor: Float = 1e-12
    private static let referenceHopDuration: Double =
        Double(DSPConfiguration.defaultHopSize) / StereoSTFTPipeline.defaultSampleRate

    private struct BandMapping {
        let startBin: Int
        let endBin: Int
        let primaryWeight: Float
        let secondaryWeight: Float
        let isInterpolated: Bool
    }

    public let buffer: SpatialSpectrumBuffer
    public let sampleRate: Double
    public let attackFactor: Float
    public let releaseFactor: Float

    private let configuration: SpatialSpectrumGridConfiguration
    private let panColumns: Int
    private let frequencyBands: Int
    private let cellCount: Int
    private let precomputedFFTSize: Int

    private let covarianceEstimator: StereoCovarianceEstimator
    private let bandMappings: UnsafeMutablePointer<BandMapping>
    private let framePowerGrid: UnsafeMutablePointer<Float>
    private let smoothedPowerGrid: UnsafeMutablePointer<Float>
    private var wasConsumerActive: Bool = false
    private var cachedSmoothingHopSize: Int = 0
    private var cachedSmoothingSampleRate: Double = 0.0
    private var cachedEffectiveAttackFactor: Float
    private var cachedEffectiveReleaseFactor: Float

    public init(
        fftSize: Int = DSPConfiguration.defaultFFTSize,
        sampleRate: Double = StereoSTFTPipeline.defaultSampleRate,
        buffer: SpatialSpectrumBuffer,
        attackFactor: Float = SpatialSpectrumAnalyzer.defaultAttackFactor,
        releaseFactor: Float = SpatialSpectrumAnalyzer.defaultReleaseFactor
    ) {
        let validFFTSize = max(4, fftSize)
        let validSampleRate =
            (sampleRate.isFinite && sampleRate > 0.0) ? sampleRate : StereoSTFTPipeline.defaultSampleRate
        let config = buffer.configuration
        let panColumns = config.panColumns
        let frequencyBands = config.frequencyBands
        let cellCount = config.cellCount

        self.buffer = buffer
        self.configuration = config
        self.panColumns = panColumns
        self.frequencyBands = frequencyBands
        self.cellCount = cellCount
        self.precomputedFFTSize = validFFTSize
        self.sampleRate = validSampleRate
        let resolvedAttack =
            attackFactor.isFinite ? min(max(attackFactor, 0.01), 1.0) : Self.defaultAttackFactor
        let resolvedRelease =
            releaseFactor.isFinite ? min(max(releaseFactor, 0.01), 1.0) : Self.defaultReleaseFactor
        self.attackFactor = resolvedAttack
        self.releaseFactor = resolvedRelease
        self.cachedEffectiveAttackFactor = resolvedAttack
        self.cachedEffectiveReleaseFactor = resolvedRelease

        let maxBinCount = validFFTSize / 2 + 1
        self.covarianceEstimator = StereoCovarianceEstimator(maxBinCount: maxBinCount)
        self.bandMappings = UnsafeMutablePointer<BandMapping>.allocate(capacity: frequencyBands)
        self.framePowerGrid = UnsafeMutablePointer<Float>.allocate(capacity: cellCount)
        self.smoothedPowerGrid = UnsafeMutablePointer<Float>.allocate(capacity: cellCount)

        let emptyMapping = BandMapping(
            startBin: 0,
            endBin: 0,
            primaryWeight: 0.0,
            secondaryWeight: 0.0,
            isInterpolated: false
        )
        self.bandMappings.initialize(repeating: emptyMapping, count: frequencyBands)
        self.framePowerGrid.initialize(repeating: 0.0, count: cellCount)
        self.smoothedPowerGrid.initialize(repeating: 0.0, count: cellCount)

        for band in 0..<frequencyBands {
            bandMappings[band] = Self.computeBandMapping(
                for: band,
                configuration: config,
                fftSize: validFFTSize,
                binCount: maxBinCount,
                sampleRate: validSampleRate
            )
        }
    }

    deinit {
        bandMappings.deallocate()
        framePowerGrid.deallocate()
        smoothedPowerGrid.deallocate()
    }

    /// Aggregates one STFT frame into the 2D pan-by-frequency grid and publishes it lock-free.
    ///
    /// Executes with zero heap allocations, zero locks, and zero ARC traffic.
    public func analyze(_ spectrum: StereoSpectrumBuffers) {
        analyze(spectrum, motionCoordinates: nil, motionBinCount: 0, axis: .space)
    }

    /// Aggregates one STFT frame into the 2D axis-by-frequency grid for the requested slit `axis`.
    ///
    /// When `axis == .motion` and `motionCoordinates` is provided, plots each bin's total energy
    /// along the shared motion axis coordinates without duplicating estimator state.
    internal func analyze(
        _ spectrum: StereoSpectrumBuffers,
        motionCoordinates: UnsafePointer<Float>?,
        motionBinCount: Int,
        axis: SpatialSlitAxis
    ) {
        guard buffer.isConsumerActive else {
            wasConsumerActive = false
            return
        }
        guard spectrum.fftSize > 0, spectrum.binCount > 1,
            spectrum.sampleRate.isFinite, spectrum.sampleRate > 0.0
        else {
            return
        }

        if !wasConsumerActive {
            covarianceEstimator.reset()
            wasConsumerActive = true
        }
        covarianceEstimator.update(from: spectrum)

        let frameGrid = framePowerGrid
        let smoothedGrid = smoothedPowerGrid
        let totalCells = cellCount
        memset(frameGrid, 0, totalCells * MemoryLayout<Float>.size)

        // With periodic Hann window and 0.5 analysis factor, a full-scale sine wave produces
        // bin magnitude ~= 0.25 * fftSize, so |X|^2 ~= fftSize^2 / 16.
        let invFullScalePower = 16.0 / Float(spectrum.fftSize * spectrum.fftSize)
        let usePrecomputed =
            spectrum.fftSize == precomputedFFTSize
            && abs(spectrum.sampleRate - sampleRate) < 1e-6

        let binCount = spectrum.binCount
        let leftReal = spectrum.leftReal
        let leftImag = spectrum.leftImag
        let rightReal = spectrum.rightReal
        let rightImag = spectrum.rightImag
        let cols = panColumns
        let estimator = covarianceEstimator
        let useMotionAxis = axis == .motion && motionCoordinates != nil

        var band = 0
        while band < frequencyBands {
            let mapping: BandMapping
            if usePrecomputed {
                mapping = bandMappings[band]
            } else {
                mapping = Self.computeBandMapping(
                    for: band,
                    configuration: configuration,
                    fftSize: spectrum.fftSize,
                    binCount: binCount,
                    sampleRate: spectrum.sampleRate
                )
            }

            let rowOffset = band * cols
            if mapping.isInterpolated {
                if mapping.primaryWeight > 0.0, mapping.startBin < binCount {
                    if useMotionAxis, let coords = motionCoordinates {
                        Self.accumulateMotionBin(
                            mapping.startBin,
                            motionCoordinates: coords,
                            motionBinCount: motionBinCount,
                            weight: mapping.primaryWeight,
                            invFullScalePower: invFullScalePower,
                            leftReal: leftReal,
                            leftImag: leftImag,
                            rightReal: rightReal,
                            rightImag: rightImag,
                            panColumns: cols,
                            rowOffset: rowOffset,
                            frameGrid: frameGrid
                        )
                    } else {
                        Self.accumulateBin(
                            mapping.startBin,
                            binCount: binCount,
                            weight: mapping.primaryWeight,
                            invFullScalePower: invFullScalePower,
                            leftReal: leftReal,
                            leftImag: leftImag,
                            rightReal: rightReal,
                            rightImag: rightImag,
                            covarianceEstimator: estimator,
                            panColumns: cols,
                            rowOffset: rowOffset,
                            frameGrid: frameGrid
                        )
                    }
                }
                if mapping.secondaryWeight > 0.0, mapping.endBin < binCount {
                    if useMotionAxis, let coords = motionCoordinates {
                        Self.accumulateMotionBin(
                            mapping.endBin,
                            motionCoordinates: coords,
                            motionBinCount: motionBinCount,
                            weight: mapping.secondaryWeight,
                            invFullScalePower: invFullScalePower,
                            leftReal: leftReal,
                            leftImag: leftImag,
                            rightReal: rightReal,
                            rightImag: rightImag,
                            panColumns: cols,
                            rowOffset: rowOffset,
                            frameGrid: frameGrid
                        )
                    } else {
                        Self.accumulateBin(
                            mapping.endBin,
                            binCount: binCount,
                            weight: mapping.secondaryWeight,
                            invFullScalePower: invFullScalePower,
                            leftReal: leftReal,
                            leftImag: leftImag,
                            rightReal: rightReal,
                            rightImag: rightImag,
                            covarianceEstimator: estimator,
                            panColumns: cols,
                            rowOffset: rowOffset,
                            frameGrid: frameGrid
                        )
                    }
                }
            } else if mapping.startBin < mapping.endBin {
                var bin = mapping.startBin
                while bin < mapping.endBin {
                    if useMotionAxis, let coords = motionCoordinates {
                        Self.accumulateMotionBin(
                            bin,
                            motionCoordinates: coords,
                            motionBinCount: motionBinCount,
                            weight: 1.0,
                            invFullScalePower: invFullScalePower,
                            leftReal: leftReal,
                            leftImag: leftImag,
                            rightReal: rightReal,
                            rightImag: rightImag,
                            panColumns: cols,
                            rowOffset: rowOffset,
                            frameGrid: frameGrid
                        )
                    } else {
                        Self.accumulateBin(
                            bin,
                            binCount: binCount,
                            weight: 1.0,
                            invFullScalePower: invFullScalePower,
                            leftReal: leftReal,
                            leftImag: leftImag,
                            rightReal: rightReal,
                            rightImag: rightImag,
                            covarianceEstimator: estimator,
                            panColumns: cols,
                            rowOffset: rowOffset,
                            frameGrid: frameGrid
                        )
                    }
                    bin &+= 1
                }
            }
            band &+= 1
        }

        let config = configuration
        let (attack, release) = resolveEffectiveSmoothingFactors(
            hopSize: spectrum.hopSize,
            sampleRate: spectrum.sampleRate
        )
        let sampleRate = spectrum.sampleRate

        buffer.writeRealtime { cells in
            var peakNormalized: Float = 0.0
            var index = 0
            while index < totalCells {
                let raw = frameGrid[index]
                let prev = smoothedGrid[index]
                let alpha = raw >= prev ? attack : release
                var next = prev + alpha * (raw - prev)
                if next < Self.powerSnapFloor {
                    next = 0.0
                }
                smoothedGrid[index] = next

                let normalized = config.normalizedMagnitude(forPower: next)
                cells[index] = normalized
                if normalized > peakNormalized {
                    peakNormalized = normalized
                }
                index &+= 1
            }
            return (sampleRate: sampleRate, peakNormalizedLevel: peakNormalized)
        }
    }

    /// Clears internal temporal smoothing and covariance state and publishes a silent frame.
    public func reset() {
        covarianceEstimator.reset()
        wasConsumerActive = false

        let totalCells = cellCount
        let byteCount = totalCells * MemoryLayout<Float>.size
        memset(framePowerGrid, 0, byteCount)
        memset(smoothedPowerGrid, 0, byteCount)

        let currentSampleRate = sampleRate
        buffer.writeRealtime { cells in
            if let baseAddress = cells.baseAddress {
                memset(baseAddress, 0, byteCount)
            }
            return (sampleRate: currentSampleRate, peakNormalizedLevel: 0.0)
        }
    }

    @inline(__always)
    private func resolveEffectiveSmoothingFactors(
        hopSize: Int,
        sampleRate: Double
    ) -> (attack: Float, release: Float) {
        if hopSize == cachedSmoothingHopSize && sampleRate == cachedSmoothingSampleRate {
            return (cachedEffectiveAttackFactor, cachedEffectiveReleaseFactor)
        }
        cachedSmoothingHopSize = hopSize
        cachedSmoothingSampleRate = sampleRate

        guard hopSize > 0, sampleRate.isFinite, sampleRate > 0.0 else {
            cachedEffectiveAttackFactor = attackFactor
            cachedEffectiveReleaseFactor = releaseFactor
            return (cachedEffectiveAttackFactor, cachedEffectiveReleaseFactor)
        }

        let hopDuration = Double(hopSize) / sampleRate
        let ratio = hopDuration / Self.referenceHopDuration
        cachedEffectiveAttackFactor = Self.scaledSmoothingFactor(base: attackFactor, hopRatio: ratio)
        cachedEffectiveReleaseFactor = Self.scaledSmoothingFactor(base: releaseFactor, hopRatio: ratio)
        return (cachedEffectiveAttackFactor, cachedEffectiveReleaseFactor)
    }

    @inline(__always)
    private static func scaledSmoothingFactor(base: Float, hopRatio: Double) -> Float {
        if base >= 1.0 || abs(hopRatio - 1.0) < 1e-6 {
            return base
        }
        guard hopRatio.isFinite, hopRatio > 0.0 else {
            return base
        }
        let clampedBase = min(max(Double(base), 0.01), 0.999_999)
        let scaled = 1.0 - pow(1.0 - clampedBase, hopRatio)
        return Float(min(max(scaled, 0.005), 1.0))
    }

    @inline(__always)
    private static func accumulateMotionBin(
        _ bin: Int,
        motionCoordinates: UnsafePointer<Float>,
        motionBinCount: Int,
        weight: Float,
        invFullScalePower: Float,
        leftReal: UnsafeMutablePointer<Float>,
        leftImag: UnsafeMutablePointer<Float>,
        rightReal: UnsafeMutablePointer<Float>,
        rightImag: UnsafeMutablePointer<Float>,
        panColumns: Int,
        rowOffset: Int,
        frameGrid: UnsafeMutablePointer<Float>
    ) {
        let lRe = leftReal[bin]
        let lIm = leftImag[bin]
        let rRe = rightReal[bin]
        let rIm = rightImag[bin]

        let eTotal = lRe * lRe + lIm * lIm + rRe * rRe + rIm * rIm
        guard eTotal > silenceEnergyFloor else {
            return
        }

        let rawCoord: Float = (bin >= 0 && bin < motionBinCount) ? motionCoordinates[bin] : 0.0
        let coord: Float = rawCoord.isFinite ? rawCoord : 0.0
        let scaledPower = eTotal * invFullScalePower * weight
        let maxCol = panColumns - 1
        let axisNorm = min(max((coord + 1.0) * 0.5, 0.0), 1.0)
        let colPos = axisNorm * Float(maxCol)
        let c0 = min(max(Int(colPos), 0), maxCol)
        let c1 = min(c0 + 1, maxCol)
        let frac = colPos - Float(c0)

        if c0 == c1 {
            frameGrid[rowOffset + c0] += scaledPower
        } else {
            frameGrid[rowOffset + c0] += scaledPower * (1.0 - frac)
            frameGrid[rowOffset + c1] += scaledPower * frac
        }
    }

    @inline(__always)
    private static func accumulateBin(
        _ bin: Int,
        binCount: Int,
        weight: Float,
        invFullScalePower: Float,
        leftReal: UnsafeMutablePointer<Float>,
        leftImag: UnsafeMutablePointer<Float>,
        rightReal: UnsafeMutablePointer<Float>,
        rightImag: UnsafeMutablePointer<Float>,
        covarianceEstimator: StereoCovarianceEstimator,
        panColumns: Int,
        rowOffset: Int,
        frameGrid: UnsafeMutablePointer<Float>
    ) {
        let lRe = leftReal[bin]
        let lIm = leftImag[bin]
        let rRe = rightReal[bin]
        let rIm = rightImag[bin]

        let eL = lRe * lRe + lIm * lIm
        let eR = rRe * rRe + rIm * rIm
        let eTotal = eL + eR
        guard eTotal > silenceEnergyFloor else {
            return
        }

        let scale = invFullScalePower * weight
        let (coherence, correlatedPan) = covarianceEstimator.decompose(
            bin: bin,
            binCount: binCount,
            fallbackLeftReal: lRe,
            fallbackLeftImag: lIm,
            fallbackRightReal: rRe,
            fallbackRightImag: rIm
        )

        let maxCol = panColumns - 1
        if coherence > 0.0 {
            let correlatedPower = eTotal * scale * coherence
            let panNorm = min(max((correlatedPan + 1.0) * 0.5, 0.0), 1.0)
            let colPos = panNorm * Float(maxCol)
            let c0 = min(max(Int(colPos), 0), maxCol)
            let c1 = min(c0 + 1, maxCol)
            let frac = colPos - Float(c0)

            if c0 == c1 {
                frameGrid[rowOffset + c0] += correlatedPower
            } else {
                frameGrid[rowOffset + c0] += correlatedPower * (1.0 - frac)
                frameGrid[rowOffset + c1] += correlatedPower * frac
            }
        }

        let uncorrelatedWeight = 1.0 - coherence
        if uncorrelatedWeight > 0.0 {
            let uncorrScale = scale * uncorrelatedWeight
            frameGrid[rowOffset] += eL * uncorrScale
            frameGrid[rowOffset + maxCol] += eR * uncorrScale
        }
    }

    @inline(__always)
    private static func computeBandMapping(
        for band: Int,
        configuration: SpatialSpectrumGridConfiguration,
        fftSize: Int,
        binCount: Int,
        sampleRate: Double
    ) -> BandMapping {
        let binStep = sampleRate / Double(fftSize)
        guard binStep > 0.0, binCount > 1 else {
            return BandMapping(startBin: 0, endBin: 0, primaryWeight: 0.0, secondaryWeight: 0.0, isInterpolated: false)
        }
        let nyquist = sampleRate * 0.5
        let bounds = configuration.bandFrequencyBounds(for: band)
        guard Double(bounds.lowHz) < nyquist else {
            return BandMapping(startBin: 0, endBin: 0, primaryWeight: 0.0, secondaryWeight: 0.0, isInterpolated: false)
        }

        let startBin = max(1, Int(ceil(Double(bounds.lowHz) / binStep)))
        let endBin = min(binCount, Int(ceil(Double(bounds.highHz) / binStep)))
        if startBin < endBin {
            return BandMapping(
                startBin: startBin,
                endBin: endBin,
                primaryWeight: 1.0,
                secondaryWeight: 0.0,
                isInterpolated: false
            )
        }

        // Sub-bin logarithmic band at low frequencies: interpolate across adjacent FFT bins
        // and smoothly taper below bin 1 instead of duplicating bin 1 uniformly into all bass bands.
        let exactBin = Double(bounds.centerHz) / binStep
        if exactBin < 1.0 {
            let weight = Float(max(0.0, exactBin * exactBin))
            return BandMapping(
                startBin: 1,
                endBin: 1,
                primaryWeight: weight,
                secondaryWeight: 0.0,
                isInterpolated: true
            )
        }

        let k0 = min(max(Int(floor(exactBin)), 1), binCount - 1)
        let k1 = min(k0 + 1, binCount - 1)
        if k0 == k1 {
            return BandMapping(
                startBin: k0,
                endBin: k0,
                primaryWeight: 1.0,
                secondaryWeight: 0.0,
                isInterpolated: true
            )
        }
        let frac = Float(exactBin - Double(k0))
        return BandMapping(
            startBin: k0,
            endBin: k1,
            primaryWeight: 1.0 - frac,
            secondaryWeight: frac,
            isInterpolated: true
        )
    }
}
