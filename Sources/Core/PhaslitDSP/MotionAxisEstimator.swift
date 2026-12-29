import Foundation

/// Pre-allocated, real-time safe temporal motion-contrast estimator operating in the STFT magnitude
/// domain.
///
/// For each frequency bin, tracks a short-term exponentially smoothed power `p_fast` (~35 ms)
/// against a strictly causal dual-window 50% running median background `p_bg = max(M_short, M_long)`
/// (~400 ms short window and ~1.2 s long window), both smoothed across a 3-bin spectral
/// neighborhood. The log-power ratio relative to `0 dB` is mapped smoothly to `[-1.0, +1.0]` via
/// `tanh(ratioDb / 5.5)`, separating steady backing components (`< 0`, left) from moving lead/riff
/// components (`> 0`, right) without machine learning or added algorithmic latency.
///
/// Both sliding medians are maintained exactly via pre-allocated ring and sorted buffers (O(W)
/// running insertion/deletion per bin per hop), ensuring zero heap allocations, zero locks, and
/// zero Swift ARC traffic on the real-time audio thread.
internal final class MotionAxisEstimator: @unchecked Sendable {
    /// Short-term foreground EMA time constant in seconds (~35 ms).
    static let fastTimeConstantSeconds: Double = 0.035

    /// Short background median window duration in seconds (~400 ms).
    static let shortWindowSeconds: Double = 0.400

    /// Long background median window duration in seconds (~1.2 s).
    static let longWindowSeconds: Double = 1.200

    /// Maximum pre-allocated sliding window length for the short median (covers up to 48 kHz / 256-sample low-latency hop and 96 kHz / 512-sample standard hop).
    static let maxShortWindowFrames: Int = 75

    /// Maximum pre-allocated sliding window length for the long median (covers up to 48 kHz / 256-sample low-latency hop and 96 kHz / 512-sample standard hop).
    static let maxLongWindowFrames: Int = 225

    private static let defaultShortWindowFrames: Int = 35
    private static let defaultLongWindowFrames: Int = 105
    private static let fallbackFastLambda: Float = 0.28
    private static let powerEpsilon: Float = 1e-20
    private static let powerSnapFloor: Float = 1e-24
    private static let scaleDb: Float = 5.5
    private static let invScaleDb: Float = 1.0 / 5.5

    /// Pre-allocated bin capacity.
    let capacity: Int

    /// Number of valid bins populated by the most recent `update(from:)` call.
    private(set) var activeCount: Int = 0

    /// Pointer to the most recently computed per-bin motion coordinates in `[-1.0, +1.0]`.
    var coordinateBuffer: UnsafePointer<Float> {
        UnsafePointer(axisCoordinates)
    }

    private let pFast: UnsafeMutablePointer<Float>
    private let shortMedians: UnsafeMutablePointer<Float>
    private let longMedians: UnsafeMutablePointer<Float>
    private let axisCoordinates: UnsafeMutablePointer<Float>

    // Flat per-bin buffers laid out as `[bin * maxWindowFrames + slot]`.
    private let shortRing: UnsafeMutablePointer<Float>
    private let shortSorted: UnsafeMutablePointer<Float>
    private let longRing: UnsafeMutablePointer<Float>
    private let longSorted: UnsafeMutablePointer<Float>

    private var shortWindowFrames: Int = defaultShortWindowFrames
    private var longWindowFrames: Int = defaultLongWindowFrames
    private var shortWriteIndex: Int = 0
    private var longWriteIndex: Int = 0
    private var isInitialized: Bool = false

    private var cachedHopSize: Int = 0
    private var cachedSampleRate: Double = 0.0
    private var cachedFastLambda: Float = fallbackFastLambda

    /// Creates a motion axis estimator with pre-allocated storage for `maxBinCount` bins.
    init(maxBinCount: Int = DSPConfiguration.defaultFFTSize / 2 + 1) {
        let validCapacity = max(1, maxBinCount)
        self.capacity = validCapacity

        self.pFast = UnsafeMutablePointer<Float>.allocate(capacity: validCapacity)
        self.shortMedians = UnsafeMutablePointer<Float>.allocate(capacity: validCapacity)
        self.longMedians = UnsafeMutablePointer<Float>.allocate(capacity: validCapacity)
        self.axisCoordinates = UnsafeMutablePointer<Float>.allocate(capacity: validCapacity)

        let shortTotal = validCapacity * Self.maxShortWindowFrames
        let longTotal = validCapacity * Self.maxLongWindowFrames

        self.shortRing = UnsafeMutablePointer<Float>.allocate(capacity: shortTotal)
        self.shortSorted = UnsafeMutablePointer<Float>.allocate(capacity: shortTotal)
        self.longRing = UnsafeMutablePointer<Float>.allocate(capacity: longTotal)
        self.longSorted = UnsafeMutablePointer<Float>.allocate(capacity: longTotal)

        self.pFast.initialize(repeating: 0.0, count: validCapacity)
        self.shortMedians.initialize(repeating: 0.0, count: validCapacity)
        self.longMedians.initialize(repeating: 0.0, count: validCapacity)
        self.axisCoordinates.initialize(repeating: 0.0, count: validCapacity)

        self.shortRing.initialize(repeating: 0.0, count: shortTotal)
        self.shortSorted.initialize(repeating: 0.0, count: shortTotal)
        self.longRing.initialize(repeating: 0.0, count: longTotal)
        self.longSorted.initialize(repeating: 0.0, count: longTotal)
    }

    deinit {
        pFast.deallocate()
        shortMedians.deallocate()
        longMedians.deallocate()
        axisCoordinates.deallocate()
        shortRing.deallocate()
        shortSorted.deallocate()
        longRing.deallocate()
        longSorted.deallocate()
    }

    /// Clears all internal buffers and running median state without allocating memory.
    func reset() {
        let binBytes = capacity * MemoryLayout<Float>.size
        memset(pFast, 0, binBytes)
        memset(shortMedians, 0, binBytes)
        memset(longMedians, 0, binBytes)
        memset(axisCoordinates, 0, binBytes)

        memset(shortRing, 0, capacity * Self.maxShortWindowFrames * MemoryLayout<Float>.size)
        memset(shortSorted, 0, capacity * Self.maxShortWindowFrames * MemoryLayout<Float>.size)
        memset(longRing, 0, capacity * Self.maxLongWindowFrames * MemoryLayout<Float>.size)
        memset(longSorted, 0, capacity * Self.maxLongWindowFrames * MemoryLayout<Float>.size)

        shortWriteIndex = 0
        longWriteIndex = 0
        activeCount = 0
        isInitialized = false
    }

    /// Updates per-bin motion axis coordinates in `[-1.0, +1.0]` from one unmodified STFT frame.
    ///
    /// Executes with zero heap allocations, zero locks, and zero ARC traffic.
    func update(from spectrum: StereoSpectrumBuffers) {
        let count = min(max(0, spectrum.binCount), capacity)
        guard count > 0 else {
            activeCount = 0
            return
        }

        let windowChanged = resolveTimingParameters(
            hopSize: spectrum.hopSize,
            sampleRate: spectrum.sampleRate
        )
        if windowChanged || count != activeCount {
            isInitialized = false
        }
        activeCount = count

        let leftReal = spectrum.leftReal
        let leftImag = spectrum.leftImag
        let rightReal = spectrum.rightReal
        let rightImag = spectrum.rightImag

        let shortWin = shortWindowFrames
        let longWin = longWindowFrames
        let shortMid = shortWin >> 1
        let longMid = longWin >> 1

        if !isInitialized {
            // Seed both windows with the first frame's power (causal edge padding) to avoid cold-start spikes.
            var bin = 0
            while bin < count {
                let lRe = leftReal[bin]
                let lIm = leftImag[bin]
                let rRe = rightReal[bin]
                let rIm = rightImag[bin]
                var power = lRe * lRe + lIm * lIm + rRe * rRe + rIm * rIm
                if !power.isFinite || power < Self.powerSnapFloor {
                    power = 0.0
                }

                pFast[bin] = power
                shortMedians[bin] = power
                longMedians[bin] = power
                axisCoordinates[bin] = 0.0

                let shortOffset = bin * Self.maxShortWindowFrames
                var s = 0
                while s < shortWin {
                    shortRing[shortOffset &+ s] = power
                    shortSorted[shortOffset &+ s] = power
                    s &+= 1
                }

                let longOffset = bin * Self.maxLongWindowFrames
                var l = 0
                while l < longWin {
                    longRing[longOffset &+ l] = power
                    longSorted[longOffset &+ l] = power
                    l &+= 1
                }
                bin &+= 1
            }

            shortWriteIndex = 1 % shortWin
            longWriteIndex = 1 % longWin
            isInitialized = true
            return
        }

        let lambda = cachedFastLambda
        let oneMinusLambda = 1.0 - lambda
        let sWrite = shortWriteIndex
        let lWrite = longWriteIndex

        var bin = 0
        while bin < count {
            let lRe = leftReal[bin]
            let lIm = leftImag[bin]
            let rRe = rightReal[bin]
            let rIm = rightImag[bin]
            var power = lRe * lRe + lIm * lIm + rRe * rRe + rIm * rIm
            if !power.isFinite || power < Self.powerSnapFloor {
                power = 0.0
            }

            var nextFast = oneMinusLambda * pFast[bin] + lambda * power
            if nextFast < Self.powerSnapFloor {
                nextFast = 0.0
            }
            pFast[bin] = nextFast

            let shortOffset = bin * Self.maxShortWindowFrames
            shortMedians[bin] = Self.updateRunningMedian(
                newValue: power,
                ring: shortRing.advanced(by: shortOffset),
                sorted: shortSorted.advanced(by: shortOffset),
                windowSize: shortWin,
                medianIndex: shortMid,
                writeIndex: sWrite
            )

            let longOffset = bin * Self.maxLongWindowFrames
            longMedians[bin] = Self.updateRunningMedian(
                newValue: power,
                ring: longRing.advanced(by: longOffset),
                sorted: longSorted.advanced(by: longOffset),
                windowSize: longWin,
                medianIndex: longMid,
                writeIndex: lWrite
            )
            bin &+= 1
        }

        shortWriteIndex = (sWrite &+ 1) % shortWin
        longWriteIndex = (lWrite &+ 1) % longWin

        // 3-bin spectral smoothing and log-ratio mapping to [-1.0, +1.0].
        let lastBin = count - 1
        bin = 0
        while bin < count {
            let prev = bin > 0 ? bin - 1 : 0
            let next = bin < lastBin ? bin + 1 : lastBin

            let sFast = 0.25 * pFast[prev] + 0.5 * pFast[bin] + 0.25 * pFast[next]
            let sShort = 0.25 * shortMedians[prev] + 0.5 * shortMedians[bin] + 0.25 * shortMedians[next]
            let sLong = 0.25 * longMedians[prev] + 0.5 * longMedians[bin] + 0.25 * longMedians[next]
            let pBg = max(sShort, sLong)

            if sFast <= Self.powerEpsilon && pBg <= Self.powerEpsilon {
                axisCoordinates[bin] = 0.0
            } else {
                let ratioDb = 10.0 * log10((sFast + Self.powerEpsilon) / (pBg + Self.powerEpsilon))
                let coord = Self.tanhFromExp(ratioDb * Self.invScaleDb)
                axisCoordinates[bin] = coord.isFinite ? min(max(coord, -1.0), 1.0) : 0.0
            }
            bin &+= 1
        }
    }

    /// Returns the most recently computed motion coordinate in `[-1.0, +1.0]` for `bin`.
    @inline(__always)
    func coordinate(at bin: Int) -> Float {
        guard bin >= 0, bin < activeCount else {
            return 0.0
        }
        return axisCoordinates[bin]
    }

    // MARK: - Private Real-Time Helpers

    @inline(__always)
    private static func updateRunningMedian(
        newValue: Float,
        ring: UnsafeMutablePointer<Float>,
        sorted: UnsafeMutablePointer<Float>,
        windowSize: Int,
        medianIndex: Int,
        writeIndex: Int
    ) -> Float {
        let oldValue = ring[writeIndex]
        ring[writeIndex] = newValue

        if oldValue == newValue {
            return sorted[medianIndex]
        }

        // Locate oldValue in sorted[0..<windowSize] via binary search.
        var low = 0
        var high = windowSize - 1
        while low < high {
            let mid = (low &+ high) >> 1
            if sorted[mid] < oldValue {
                low = mid &+ 1
            } else {
                high = mid
            }
        }
        var idx = low

        if newValue > oldValue {
            let limit = windowSize - 1
            while idx < limit && sorted[idx &+ 1] < newValue {
                sorted[idx] = sorted[idx &+ 1]
                idx &+= 1
            }
            sorted[idx] = newValue
        } else {
            while idx > 0 && sorted[idx &- 1] > newValue {
                sorted[idx] = sorted[idx &- 1]
                idx &-= 1
            }
            sorted[idx] = newValue
        }

        return sorted[medianIndex]
    }

    @inline(__always)
    private func resolveTimingParameters(hopSize: Int, sampleRate: Double) -> Bool {
        if hopSize == cachedHopSize && sampleRate == cachedSampleRate {
            return false
        }
        cachedHopSize = hopSize
        cachedSampleRate = sampleRate

        guard hopSize > 0, sampleRate.isFinite, sampleRate > 0.0 else {
            cachedFastLambda = Self.fallbackFastLambda
            let changed =
                shortWindowFrames != Self.defaultShortWindowFrames
                || longWindowFrames != Self.defaultLongWindowFrames
            shortWindowFrames = Self.defaultShortWindowFrames
            longWindowFrames = Self.defaultLongWindowFrames
            return changed
        }

        let hopDuration = Double(hopSize) / sampleRate
        let rawLambda = 1.0 - exp(-hopDuration / Self.fastTimeConstantSeconds)
        cachedFastLambda = Float(min(max(rawLambda, 0.01), 1.0))

        let rawShort = Int(round(Self.shortWindowSeconds / hopDuration))
        let rawLong = Int(round(Self.longWindowSeconds / hopDuration))

        // Keep window lengths odd within pre-allocated bounds for a unique median index.
        let clampedShort = Self.clampedOddWindow(rawShort, minVal: 3, maxVal: Self.maxShortWindowFrames)
        let clampedLong = Self.clampedOddWindow(rawLong, minVal: max(5, clampedShort), maxVal: Self.maxLongWindowFrames)

        let changed = clampedShort != shortWindowFrames || clampedLong != longWindowFrames
        shortWindowFrames = clampedShort
        longWindowFrames = clampedLong
        return changed
    }

    @inline(__always)
    private static func clampedOddWindow(_ value: Int, minVal: Int, maxVal: Int) -> Int {
        var clamped = min(max(value, minVal), maxVal)
        if clamped & 1 == 0 {
            clamped = clamped < maxVal ? clamped + 1 : clamped - 1
        }
        return clamped
    }

    /// Computes `tanh(x)` using only allowlisted `expf` to satisfy static Mach-O real-time checks.
    @inline(__always)
    private static func tanhFromExp(_ x: Float) -> Float {
        if x >= 10.0 {
            return 1.0
        }
        if x <= -10.0 {
            return -1.0
        }
        if x >= 0.0 {
            let e = exp(-2.0 * x)
            return (1.0 - e) / (1.0 + e)
        } else {
            let e = exp(2.0 * x)
            return (e - 1.0) / (e + 1.0)
        }
    }
}
