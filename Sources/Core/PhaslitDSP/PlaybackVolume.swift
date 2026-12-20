import CPhaslitAtomics
import Foundation

/// Preset-independent real-time parameters for main playback volume and mute control.
///
/// Shared across live capture and local file playback so relative volume balance against
/// hardware input monitoring remains independent of `SpatialParameters` and `SpatialPreset`.
public struct PlaybackVolumeParameters: Equatable, Hashable, Sendable, Codable {
    /// Allowed linear main playback gain range (`0.0` = silence, `1.0` = unity 0 dB; no boost above unity).
    public static let gainRange: ClosedRange<Float> = 0.0...1.0
    /// Default linear main playback gain (`1.0`, unity).
    public static let defaultGain: Float = 1.0

    /// Linear playback output gain clamped to `gainRange` (`0.0...1.0`).
    public var gain: Float {
        didSet {
            gain = Self.sanitizeGain(gain)
        }
    }

    /// When `true`, smoothly ramps main playback output to silence while preserving `gain`.
    public var isMuted: Bool

    /// Effective target linear gain applied on the audio thread (`0.0` when muted, otherwise `gain`).
    public var effectiveGain: Float {
        isMuted ? 0.0 : gain
    }

    public init(
        gain: Float = PlaybackVolumeParameters.defaultGain,
        isMuted: Bool = false
    ) {
        self.gain = Self.sanitizeGain(gain)
        self.isMuted = isMuted
    }

    /// Sanitizes an arbitrary gain value into `gainRange`, falling back to `defaultGain` for non-finite inputs.
    public static func sanitizeGain(_ value: Float) -> Float {
        guard value.isFinite else {
            return defaultGain
        }
        return min(max(value, gainRange.lowerBound), gainRange.upperBound)
    }

    // MARK: - Codable

    private enum CodingKeys: String, CodingKey {
        case gain
        case isMuted
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedGain: Float
        if let rawGain = try? container.decodeIfPresent(Double.self, forKey: .gain) {
            decodedGain = Float(rawGain)
        } else {
            decodedGain = Self.defaultGain
        }
        let decodedMuted = (try? container.decodeIfPresent(Bool.self, forKey: .isMuted)) ?? false
        self.init(gain: decodedGain, isMuted: decodedMuted)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(gain, forKey: .gain)
        try container.encode(isMuted, forKey: .isMuted)
    }
}

/// Wait-free, lock-free bridge passing main playback volume and mute state from UI / control
/// threads to real-time audio rendering threads (live capture IOProc and file playback AU).
///
/// Writers serialize using an internal non-real-time lock and publish a consistent snapshot
/// through a C11 atomic seqlock (`PhaslitAtomicPlaybackVolume`). Real-time callers invoke
/// `tryLoadRealtime()` or `tryLoadRealtime(from:)` with zero locks, zero spins, zero heap
/// allocations, and zero Swift ARC traffic.
public final class PlaybackVolumeStore: @unchecked Sendable {
    package let pointer: UnsafeMutablePointer<PhaslitAtomicPlaybackVolume>
    private let writerLock = NSLock()
    private var latestWritten: PlaybackVolumeParameters

    public init(initial: PlaybackVolumeParameters = PlaybackVolumeParameters()) {
        self.latestWritten = initial
        self.pointer = UnsafeMutablePointer<PhaslitAtomicPlaybackVolume>.allocate(capacity: 1)
        phaslit_atomic_playback_volume_init(
            self.pointer,
            initial.gain,
            Self.encodeFlags(isMuted: initial.isMuted)
        )
    }

    deinit {
        pointer.deallocate()
    }

    /// Publishes a new playback volume snapshot for the real-time audio thread.
    ///
    /// Safe to call from any non-real-time thread (such as `@MainActor` UI handlers).
    public func store(_ parameters: PlaybackVolumeParameters) {
        writerLock.lock()
        latestWritten = parameters
        phaslit_atomic_playback_volume_store(
            pointer,
            parameters.gain,
            Self.encodeFlags(isMuted: parameters.isMuted)
        )
        writerLock.unlock()
    }

    /// Atomically transforms and publishes the current playback volume snapshot from a non-real-time thread.
    @discardableResult
    public func update(_ transform: (inout PlaybackVolumeParameters) -> Void) -> PlaybackVolumeParameters {
        writerLock.lock()
        var next = latestWritten
        transform(&next)
        latestWritten = next
        phaslit_atomic_playback_volume_store(
            pointer,
            next.gain,
            Self.encodeFlags(isMuted: next.isMuted)
        )
        writerLock.unlock()
        return next
    }

    /// Returns the most recently published playback volume parameters for UI / non-real-time inspection.
    public func load() -> PlaybackVolumeParameters {
        writerLock.lock()
        let snapshot = latestWritten
        writerLock.unlock()
        return snapshot
    }

    /// Wait-free, lock-free snapshot read for the real-time audio thread.
    ///
    /// Returns `nil` only if a writer is concurrently mid-update; real-time callers should retain
    /// their previously cached parameters for the current render callback and retry on the next callback.
    public func tryLoadRealtime() -> PlaybackVolumeParameters? {
        Self.tryLoadRealtime(from: pointer)
    }

    /// Wait-free, lock-free, ARC-free snapshot read directly from the raw C11 atomic struct pointer.
    ///
    /// Intended for real-time render contexts that hold `pointer` directly while the owning
    /// session or audio unit keeps `PlaybackVolumeStore` alive until after audio rendering stops.
    package static func tryLoadRealtime(
        from pointer: UnsafePointer<PhaslitAtomicPlaybackVolume>
    ) -> PlaybackVolumeParameters? {
        var gain: Float = 0
        var flags: UInt32 = 0
        guard phaslit_atomic_playback_volume_try_load(pointer, &gain, &flags) else {
            return nil
        }
        let isMuted = (flags & UInt32(PHASLIT_PLAYBACK_VOLUME_FLAG_MUTED)) != 0
        return PlaybackVolumeParameters(gain: gain, isMuted: isMuted)
    }

    private static func encodeFlags(isMuted: Bool) -> UInt32 {
        isMuted ? UInt32(PHASLIT_PLAYBACK_VOLUME_FLAG_MUTED) : 0
    }
}

/// Real-time safe 1-pole exponential gain smoother preventing click and zipper noise on main
/// playback volume and mute transitions.
///
/// Uses double-precision internal accumulation so small per-sample increments never stall against
/// 32-bit float rounding near unity gain, while remaining a POD value type that embeds directly
/// inside real-time render contexts with zero heap allocations or Swift ARC traffic.
public struct PlaybackGainSmoother: Equatable, Sendable {
    /// Default smoothing time constant (`5 ms`, reaching ~99.3% convergence within ~25 ms).
    public static let defaultTimeConstantSeconds: Double = 0.005
    /// Threshold below which `currentGain` snaps directly to `target` to avoid denormal floats.
    public static let convergenceEpsilon: Float = 1e-6

    private var currentGainStorage: Double
    private let smoothingCoefficientStorage: Double

    /// Current smoothed linear gain.
    public var currentGain: Float {
        Float(currentGainStorage)
    }

    /// Per-sample 1-pole smoothing coefficient `alpha = 1 - exp(-1 / (tau * sampleRate))`.
    public var smoothingCoefficient: Float {
        Float(smoothingCoefficientStorage)
    }

    public init(
        initialGain: Float = PlaybackVolumeParameters.defaultGain,
        sampleRate: Double = StereoSTFTPipeline.defaultSampleRate,
        timeConstantSeconds: Double = PlaybackGainSmoother.defaultTimeConstantSeconds
    ) {
        self.currentGainStorage = Double(PlaybackVolumeParameters.sanitizeGain(initialGain))
        self.smoothingCoefficientStorage = Self.doubleCoefficient(
            sampleRate: sampleRate,
            timeConstantSeconds: timeConstantSeconds
        )
    }

    /// Computes the per-sample 1-pole smoothing coefficient `1 - exp(-1 / (timeConstantSeconds * sampleRate))`.
    ///
    /// Returns `1.0` (immediate step) if `sampleRate` or `timeConstantSeconds` is non-positive or non-finite.
    public static func coefficient(sampleRate: Double, timeConstantSeconds: Double) -> Float {
        Float(doubleCoefficient(sampleRate: sampleRate, timeConstantSeconds: timeConstantSeconds))
    }

    /// Advances the smoother by one sample frame toward `target` and returns the smoothed gain.
    @inline(__always)
    public mutating func nextGain(target: Float) -> Float {
        let sanitizedTarget = Double(PlaybackVolumeParameters.sanitizeGain(target))
        let delta = sanitizedTarget - currentGainStorage
        if abs(delta) <= Double(Self.convergenceEpsilon) {
            currentGainStorage = sanitizedTarget
        } else {
            currentGainStorage += smoothingCoefficientStorage * delta
        }
        return Float(currentGainStorage)
    }

    /// Immediately resets the smoother state to `gain` without ramping.
    public mutating func reset(to gain: Float) {
        currentGainStorage = Double(PlaybackVolumeParameters.sanitizeGain(gain))
    }

    /// Applies smoothed gain in place to planar stereo buffers (`frameCount` samples per channel).
    public mutating func applyPlanar(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int,
        targetGain: Float
    ) {
        guard frameCount > 0 else {
            return
        }
        let sanitizedTarget = Double(PlaybackVolumeParameters.sanitizeGain(targetGain))
        if abs(sanitizedTarget - currentGainStorage) <= Double(Self.convergenceEpsilon) {
            currentGainStorage = sanitizedTarget
            if sanitizedTarget >= 1.0 {
                return
            }
            if sanitizedTarget <= 0.0 {
                let byteCount = frameCount * MemoryLayout<Float>.size
                memset(left, 0, byteCount)
                memset(right, 0, byteCount)
                return
            }
            let gain = Float(sanitizedTarget)
            for frame in 0..<frameCount {
                left[frame] *= gain
                right[frame] *= gain
            }
            return
        }

        let targetFloat = Float(sanitizedTarget)
        for frame in 0..<frameCount {
            let gain = nextGain(target: targetFloat)
            left[frame] *= gain
            right[frame] *= gain
        }
    }

    /// Applies smoothed gain in place to an interleaved stereo buffer (`frameCount * 2` floats).
    public mutating func applyInterleavedStereo(
        samples: UnsafeMutablePointer<Float>,
        frameCount: Int,
        targetGain: Float
    ) {
        guard frameCount > 0 else {
            return
        }
        let sanitizedTarget = Double(PlaybackVolumeParameters.sanitizeGain(targetGain))
        if abs(sanitizedTarget - currentGainStorage) <= Double(Self.convergenceEpsilon) {
            currentGainStorage = sanitizedTarget
            if sanitizedTarget >= 1.0 {
                return
            }
            if sanitizedTarget <= 0.0 {
                let byteCount = frameCount * 2 * MemoryLayout<Float>.size
                memset(samples, 0, byteCount)
                return
            }
            let gain = Float(sanitizedTarget)
            for frame in 0..<frameCount {
                let base = frame * 2
                samples[base] *= gain
                samples[base + 1] *= gain
            }
            return
        }

        let targetFloat = Float(sanitizedTarget)
        for frame in 0..<frameCount {
            let gain = nextGain(target: targetFloat)
            let base = frame * 2
            samples[base] *= gain
            samples[base + 1] *= gain
        }
    }

    private static func doubleCoefficient(sampleRate: Double, timeConstantSeconds: Double) -> Double {
        guard sampleRate.isFinite, sampleRate > 0, timeConstantSeconds.isFinite, timeConstantSeconds > 0 else {
            return 1.0
        }
        let alpha = 1.0 - exp(-1.0 / (timeConstantSeconds * sampleRate))
        guard alpha.isFinite else {
            return 1.0
        }
        return min(max(alpha, 1e-6), 1.0)
    }
}
