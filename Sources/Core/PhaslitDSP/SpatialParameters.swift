import CPhaslitAtomics
import Foundation

/// Processing mode for spatial pan-based masking.
public enum SpatialIsolationMode: String, Sendable, Equatable, CaseIterable, Codable {
    /// Retains components near the target pan position and attenuates outside components.
    case isolate
    /// Attenuates components near the target pan position and retains outside components.
    case cut
}

/// Separation axis projected onto the horizontal `[-1.0, +1.0]` slit coordinate.
public enum SpatialSlitAxis: String, Sendable, Equatable, CaseIterable, Codable {
    /// Stereo spatial pan estimated from L/R covariance (`-1.0` = hard L, `+1.0` = hard R).
    case space
    /// Temporal motion contrast comparing short-term energy against a dual-window median background
    /// (`-1.0` = steady backing, `+1.0` = moving lead/riff; supports both mono and stereo inputs).
    case motion
}

/// Real-time controllable parameters for stereo spatial isolation / cutting.
public struct SpatialParameters: Sendable, Equatable, Codable {
    public static let panRange: ClosedRange<Float> = -1.0...1.0
    public static let widthRange: ClosedRange<Float> = 0.05...2.0
    public static let depthRange: ClosedRange<Float> = 0.0...1.0
    public static let frequencyRange: ClosedRange<Float> = 20.0...20_000.0
    public static let makeupGainRange: ClosedRange<Float> = 0.0...12.0

    public static let defaultPan: Float = 0.0
    public static let defaultWidth: Float = 0.35
    public static let defaultDepth: Float = 1.0
    public static let defaultHPFFrequencyHz: Float = 80.0
    public static let defaultLPFFrequencyHz: Float = 12_000.0
    public static let defaultMakeupGainDb: Float = 0.0

    /// Target stereo pan position in `[-1.0, +1.0]` (`-1.0` = hard left, `0.0` = center, `+1.0` = hard right).
    public var pan: Float {
        didSet {
            pan = Self.sanitize(pan, range: Self.panRange, fallback: Self.defaultPan)
        }
    }

    /// Full-width at half-maximum (FWHM) of the spatial soft mask in pan units (`[0.05, 2.0]`).
    public var width: Float {
        didSet {
            width = Self.sanitize(width, range: Self.widthRange, fallback: Self.defaultWidth)
        }
    }

    /// Masking mode (`isolate` extracts the target position; `cut` removes it).
    public var mode: SpatialIsolationMode

    /// Horizontal separation axis (`space` = stereo pan, `motion` = temporal backing-vs-lead contrast).
    public var axis: SpatialSlitAxis

    /// Mask attenuation strength in `[0.0, 1.0]` (`0.0` = no attenuation, `1.0` = full mask).
    public var depth: Float {
        didSet {
            depth = Self.sanitize(depth, range: Self.depthRange, fallback: Self.defaultDepth)
        }
    }

    /// When `true`, sums the processed stereo output to mono and delivers it identically to both channels.
    public var monoMonitor: Bool

    /// When `true`, bypasses spatial masking, mono monitoring, and makeup gain to pass the input spectrum unmodified.
    public var bypass: Bool

    /// When `true`, enables the frequency-domain high-pass filter (HPF).
    public var hpfEnabled: Bool

    /// High-pass filter cutoff frequency in Hz (`[20.0, 20_000.0]`).
    public var hpfFrequencyHz: Float {
        didSet {
            hpfFrequencyHz = Self.sanitize(
                hpfFrequencyHz,
                range: Self.frequencyRange,
                fallback: Self.defaultHPFFrequencyHz
            )
        }
    }

    /// When `true`, enables the frequency-domain low-pass filter (LPF).
    public var lpfEnabled: Bool

    /// Low-pass filter cutoff frequency in Hz (`[20.0, 20_000.0]`).
    public var lpfFrequencyHz: Float {
        didSet {
            lpfFrequencyHz = Self.sanitize(
                lpfFrequencyHz,
                range: Self.frequencyRange,
                fallback: Self.defaultLPFFrequencyHz
            )
        }
    }

    /// Wet-path makeup gain in dB (`[0.0, 12.0]`), applied after masking/filtering/mono monitoring
    /// and before the `bypass` crossfade.
    public var makeupGainDb: Float {
        didSet {
            makeupGainDb = Self.sanitize(
                makeupGainDb,
                range: Self.makeupGainRange,
                fallback: Self.defaultMakeupGainDb
            )
        }
    }

    public init(
        pan: Float = SpatialParameters.defaultPan,
        width: Float = SpatialParameters.defaultWidth,
        mode: SpatialIsolationMode = .isolate,
        axis: SpatialSlitAxis = .space,
        depth: Float = SpatialParameters.defaultDepth,
        monoMonitor: Bool = false,
        bypass: Bool = false,
        hpfEnabled: Bool = false,
        hpfFrequencyHz: Float = SpatialParameters.defaultHPFFrequencyHz,
        lpfEnabled: Bool = false,
        lpfFrequencyHz: Float = SpatialParameters.defaultLPFFrequencyHz,
        makeupGainDb: Float = SpatialParameters.defaultMakeupGainDb
    ) {
        self.pan = Self.sanitize(pan, range: Self.panRange, fallback: Self.defaultPan)
        self.width = Self.sanitize(width, range: Self.widthRange, fallback: Self.defaultWidth)
        self.mode = mode
        self.axis = axis
        self.depth = Self.sanitize(depth, range: Self.depthRange, fallback: Self.defaultDepth)
        self.monoMonitor = monoMonitor
        self.bypass = bypass
        self.hpfEnabled = hpfEnabled
        self.hpfFrequencyHz = Self.sanitize(
            hpfFrequencyHz,
            range: Self.frequencyRange,
            fallback: Self.defaultHPFFrequencyHz
        )
        self.lpfEnabled = lpfEnabled
        self.lpfFrequencyHz = Self.sanitize(
            lpfFrequencyHz,
            range: Self.frequencyRange,
            fallback: Self.defaultLPFFrequencyHz
        )
        self.makeupGainDb = Self.sanitize(
            makeupGainDb,
            range: Self.makeupGainRange,
            fallback: Self.defaultMakeupGainDb
        )
    }

    private enum CodingKeys: String, CodingKey {
        case pan
        case width
        case mode
        case axis
        case depth
        case monoMonitor
        case bypass
        case hpfEnabled
        case hpfFrequencyHz
        case lpfEnabled
        case lpfFrequencyHz
        case makeupGainDb
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        let decodedPan = Self.decodeFloat(from: container, forKey: .pan, fallback: Self.defaultPan)
        let decodedWidth = Self.decodeFloat(from: container, forKey: .width, fallback: Self.defaultWidth)
        let decodedMode: SpatialIsolationMode
        if let rawMode = try? container.decodeIfPresent(String.self, forKey: .mode),
            let parsedMode = SpatialIsolationMode(rawValue: rawMode)
        {
            decodedMode = parsedMode
        } else {
            decodedMode = .isolate
        }
        let decodedAxis: SpatialSlitAxis
        if let rawAxis = try? container.decodeIfPresent(String.self, forKey: .axis),
            let parsedAxis = SpatialSlitAxis(rawValue: rawAxis)
        {
            decodedAxis = parsedAxis
        } else {
            decodedAxis = .space
        }
        let decodedDepth = Self.decodeFloat(from: container, forKey: .depth, fallback: Self.defaultDepth)
        let decodedMonoMonitor = (try? container.decodeIfPresent(Bool.self, forKey: .monoMonitor)) ?? false
        let decodedBypass = (try? container.decodeIfPresent(Bool.self, forKey: .bypass)) ?? false
        let decodedHPFEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .hpfEnabled)) ?? false
        let decodedHPFFrequencyHz = Self.decodeFloat(
            from: container,
            forKey: .hpfFrequencyHz,
            fallback: Self.defaultHPFFrequencyHz
        )
        let decodedLPFEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .lpfEnabled)) ?? false
        let decodedLPFFrequencyHz = Self.decodeFloat(
            from: container,
            forKey: .lpfFrequencyHz,
            fallback: Self.defaultLPFFrequencyHz
        )
        let decodedMakeupGainDb = Self.decodeFloat(
            from: container,
            forKey: .makeupGainDb,
            fallback: Self.defaultMakeupGainDb
        )

        self.init(
            pan: decodedPan,
            width: decodedWidth,
            mode: decodedMode,
            axis: decodedAxis,
            depth: decodedDepth,
            monoMonitor: decodedMonoMonitor,
            bypass: decodedBypass,
            hpfEnabled: decodedHPFEnabled,
            hpfFrequencyHz: decodedHPFFrequencyHz,
            lpfEnabled: decodedLPFEnabled,
            lpfFrequencyHz: decodedLPFFrequencyHz,
            makeupGainDb: decodedMakeupGainDb
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(pan, forKey: .pan)
        try container.encode(width, forKey: .width)
        try container.encode(mode, forKey: .mode)
        try container.encode(axis, forKey: .axis)
        try container.encode(depth, forKey: .depth)
        try container.encode(monoMonitor, forKey: .monoMonitor)
        try container.encode(bypass, forKey: .bypass)
        try container.encode(hpfEnabled, forKey: .hpfEnabled)
        try container.encode(hpfFrequencyHz, forKey: .hpfFrequencyHz)
        try container.encode(lpfEnabled, forKey: .lpfEnabled)
        try container.encode(lpfFrequencyHz, forKey: .lpfFrequencyHz)
        try container.encode(makeupGainDb, forKey: .makeupGainDb)
    }

    /// Returns a copy normalized for preset storage (sanitized values with `bypass` disabled).
    public var normalizedForPreset: SpatialParameters {
        SpatialParameters(
            pan: pan,
            width: width,
            mode: mode,
            axis: axis,
            depth: depth,
            monoMonitor: monoMonitor,
            bypass: false,
            hpfEnabled: hpfEnabled,
            hpfFrequencyHz: hpfFrequencyHz,
            lpfEnabled: lpfEnabled,
            lpfFrequencyHz: lpfFrequencyHz,
            makeupGainDb: makeupGainDb
        )
    }

    /// Returns a copy with all audio-processing fields replaced by `presetParameters` while preserving `bypass`.
    public func applyingPresetParameters(_ presetParameters: SpatialParameters) -> SpatialParameters {
        SpatialParameters(
            pan: presetParameters.pan,
            width: presetParameters.width,
            mode: presetParameters.mode,
            axis: presetParameters.axis,
            depth: presetParameters.depth,
            monoMonitor: presetParameters.monoMonitor,
            bypass: bypass,
            hpfEnabled: presetParameters.hpfEnabled,
            hpfFrequencyHz: presetParameters.hpfFrequencyHz,
            lpfEnabled: presetParameters.lpfEnabled,
            lpfFrequencyHz: presetParameters.lpfFrequencyHz,
            makeupGainDb: presetParameters.makeupGainDb
        )
    }

    /// Compares all audio-processing parameters (excluding `bypass`) with a small floating-point tolerance.
    public func matchesAudioSettings(of other: SpatialParameters) -> Bool {
        let normalizedTolerance: Float = 1e-4
        let frequencyToleranceHz: Float = 0.5
        return mode == other.mode
            && axis == other.axis
            && monoMonitor == other.monoMonitor
            && hpfEnabled == other.hpfEnabled
            && lpfEnabled == other.lpfEnabled
            && abs(pan - other.pan) <= normalizedTolerance
            && abs(width - other.width) <= normalizedTolerance
            && abs(depth - other.depth) <= normalizedTolerance
            && abs(hpfFrequencyHz - other.hpfFrequencyHz) <= frequencyToleranceHz
            && abs(lpfFrequencyHz - other.lpfFrequencyHz) <= frequencyToleranceHz
            && abs(makeupGainDb - other.makeupGainDb) <= normalizedTolerance
    }

    private static func decodeFloat(
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys,
        fallback: Float
    ) -> Float {
        guard let decoded = try? container.decodeIfPresent(Double.self, forKey: key) else {
            return fallback
        }
        return Float(decoded)
    }

    private static func sanitize(_ value: Float, range: ClosedRange<Float>, fallback: Float) -> Float {
        guard value.isFinite else {
            return fallback
        }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    fileprivate var packedFlags: UInt32 {
        var bits: UInt32 = 0
        if mode == .cut {
            bits |= 1 << 0
        }
        if monoMonitor {
            bits |= 1 << 1
        }
        if bypass {
            bits |= 1 << 2
        }
        if hpfEnabled {
            bits |= 1 << 3
        }
        if lpfEnabled {
            bits |= 1 << 4
        }
        if axis == .motion {
            bits |= 1 << 5
        }
        return bits
    }

    fileprivate init(w0: UInt32, w1: UInt32, w2: UInt32, w3: UInt32, w4: UInt32, w5: UInt32, w6: UInt32) {
        self.init(
            pan: Float(bitPattern: w0),
            width: Float(bitPattern: w1),
            mode: (w3 & (1 << 0)) != 0 ? .cut : .isolate,
            axis: (w3 & (1 << 5)) != 0 ? .motion : .space,
            depth: Float(bitPattern: w2),
            monoMonitor: (w3 & (1 << 1)) != 0,
            bypass: (w3 & (1 << 2)) != 0,
            hpfEnabled: (w3 & (1 << 3)) != 0,
            hpfFrequencyHz: Float(bitPattern: w4),
            lpfEnabled: (w3 & (1 << 4)) != 0,
            lpfFrequencyHz: Float(bitPattern: w5),
            makeupGainDb: Float(bitPattern: w6)
        )
    }
}

/// Wait-free, lock-free parameter bridge from UI/control threads to the real-time audio thread.
///
/// Writers serialize using an internal non-real-time lock and publish a consistent 224-bit snapshot
/// through a C11 atomic seqlock (`PhaslitAtomicParamBlock`). Real-time audio callers invoke
/// `tryLoadRealtime()`, which performs a single wait-free atomic check with zero locks, zero spins,
/// zero heap allocations, and zero ARC traffic.
public final class SpatialParameterStore: @unchecked Sendable {
    private let block: UnsafeMutablePointer<PhaslitAtomicParamBlock>
    private let writerLock = NSLock()
    private var latestWritten: SpatialParameters

    public init(initial: SpatialParameters = SpatialParameters()) {
        self.latestWritten = initial
        self.block = UnsafeMutablePointer<PhaslitAtomicParamBlock>.allocate(capacity: 1)
        phaslit_atomic_param_init(
            self.block,
            initial.pan.bitPattern,
            initial.width.bitPattern,
            initial.depth.bitPattern,
            initial.packedFlags,
            initial.hpfFrequencyHz.bitPattern,
            initial.lpfFrequencyHz.bitPattern,
            initial.makeupGainDb.bitPattern
        )
    }

    deinit {
        block.deallocate()
    }

    /// Publishes a new parameter snapshot for the real-time audio thread.
    ///
    /// Safe to call from any non-real-time thread (such as `@MainActor` UI handlers).
    public func store(_ parameters: SpatialParameters) {
        writerLock.lock()
        latestWritten = parameters
        phaslit_atomic_param_store(
            block,
            parameters.pan.bitPattern,
            parameters.width.bitPattern,
            parameters.depth.bitPattern,
            parameters.packedFlags,
            parameters.hpfFrequencyHz.bitPattern,
            parameters.lpfFrequencyHz.bitPattern,
            parameters.makeupGainDb.bitPattern
        )
        writerLock.unlock()
    }

    /// Atomically transforms and publishes the current parameter snapshot from a non-real-time thread.
    @discardableResult
    public func update(_ transform: (inout SpatialParameters) -> Void) -> SpatialParameters {
        writerLock.lock()
        var next = latestWritten
        transform(&next)
        latestWritten = next
        phaslit_atomic_param_store(
            block,
            next.pan.bitPattern,
            next.width.bitPattern,
            next.depth.bitPattern,
            next.packedFlags,
            next.hpfFrequencyHz.bitPattern,
            next.lpfFrequencyHz.bitPattern,
            next.makeupGainDb.bitPattern
        )
        writerLock.unlock()
        return next
    }

    /// Returns the most recently published parameters for UI / non-real-time inspection.
    public func load() -> SpatialParameters {
        writerLock.lock()
        let snapshot = latestWritten
        writerLock.unlock()
        return snapshot
    }

    /// Wait-free, lock-free snapshot read for the real-time audio thread.
    ///
    /// Returns `nil` only if a writer is concurrently mid-update; callers should retain their
    /// previous cached parameters for the current STFT hop and retry on the next hop.
    public func tryLoadRealtime() -> SpatialParameters? {
        var w0: UInt32 = 0
        var w1: UInt32 = 0
        var w2: UInt32 = 0
        var w3: UInt32 = 0
        var w4: UInt32 = 0
        var w5: UInt32 = 0
        var w6: UInt32 = 0
        guard phaslit_atomic_param_try_load(block, &w0, &w1, &w2, &w3, &w4, &w5, &w6) else {
            return nil
        }
        return SpatialParameters(w0: w0, w1: w1, w2: w2, w3: w3, w4: w4, w5: w5, w6: w6)
    }
}
