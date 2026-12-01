import CPhaslitAtomics
import Foundation

/// Processing mode for spatial pan-based masking.
public enum SpatialIsolationMode: String, Sendable, Equatable, CaseIterable {
    /// Retains components near the target pan position and attenuates outside components.
    case isolate
    /// Attenuates components near the target pan position and retains outside components.
    case cut
}

/// Real-time controllable parameters for stereo spatial isolation / cutting.
public struct SpatialParameters: Sendable, Equatable {
    public static let panRange: ClosedRange<Float> = -1.0...1.0
    public static let widthRange: ClosedRange<Float> = 0.05...2.0
    public static let depthRange: ClosedRange<Float> = 0.0...1.0
    public static let frequencyRange: ClosedRange<Float> = 20.0...20_000.0

    public static let defaultPan: Float = 0.0
    public static let defaultWidth: Float = 0.35
    public static let defaultDepth: Float = 1.0
    public static let defaultHPFFrequencyHz: Float = 80.0
    public static let defaultLPFFrequencyHz: Float = 12_000.0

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

    /// Mask attenuation strength in `[0.0, 1.0]` (`0.0` = no attenuation, `1.0` = full mask).
    public var depth: Float {
        didSet {
            depth = Self.sanitize(depth, range: Self.depthRange, fallback: Self.defaultDepth)
        }
    }

    /// When `true`, sums the processed stereo output to mono and delivers it identically to both channels.
    public var monoMonitor: Bool

    /// When `true`, bypasses spatial masking and mono monitoring to pass the input spectrum unmodified.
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

    public init(
        pan: Float = SpatialParameters.defaultPan,
        width: Float = SpatialParameters.defaultWidth,
        mode: SpatialIsolationMode = .isolate,
        depth: Float = SpatialParameters.defaultDepth,
        monoMonitor: Bool = false,
        bypass: Bool = false,
        hpfEnabled: Bool = false,
        hpfFrequencyHz: Float = SpatialParameters.defaultHPFFrequencyHz,
        lpfEnabled: Bool = false,
        lpfFrequencyHz: Float = SpatialParameters.defaultLPFFrequencyHz
    ) {
        self.pan = Self.sanitize(pan, range: Self.panRange, fallback: Self.defaultPan)
        self.width = Self.sanitize(width, range: Self.widthRange, fallback: Self.defaultWidth)
        self.mode = mode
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
        return bits
    }

    fileprivate init(w0: UInt32, w1: UInt32, w2: UInt32, w3: UInt32, w4: UInt32, w5: UInt32) {
        self.init(
            pan: Float(bitPattern: w0),
            width: Float(bitPattern: w1),
            mode: (w3 & (1 << 0)) != 0 ? .cut : .isolate,
            depth: Float(bitPattern: w2),
            monoMonitor: (w3 & (1 << 1)) != 0,
            bypass: (w3 & (1 << 2)) != 0,
            hpfEnabled: (w3 & (1 << 3)) != 0,
            hpfFrequencyHz: Float(bitPattern: w4),
            lpfEnabled: (w3 & (1 << 4)) != 0,
            lpfFrequencyHz: Float(bitPattern: w5)
        )
    }
}

/// Wait-free, lock-free parameter bridge from UI/control threads to the real-time audio thread.
///
/// Writers serialize using an internal non-real-time lock and publish a consistent 192-bit snapshot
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
            initial.lpfFrequencyHz.bitPattern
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
            parameters.lpfFrequencyHz.bitPattern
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
            next.lpfFrequencyHz.bitPattern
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
        guard phaslit_atomic_param_try_load(block, &w0, &w1, &w2, &w3, &w4, &w5) else {
            return nil
        }
        return SpatialParameters(w0: w0, w1: w1, w2: w2, w3: w3, w4: w4, w5: w5)
    }
}
