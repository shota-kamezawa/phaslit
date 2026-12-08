import Foundation

/// Semitone pitch transposition value constrained to ±12 semitones in 1-semitone integer steps.
///
/// Shared across file playback, live capture, application state, and UI layers so transposition
/// bounds, clamping, stepping, and cent conversions remain consistent everywhere.
public struct PitchTranspose: Sendable, Equatable, Hashable, Comparable {
    public static let minSemitones: Int = -12
    public static let maxSemitones: Int = 12
    public static let defaultSemitones: Int = 0
    public static let stepSemitones: Int = 1
    public static let semitoneRange: ClosedRange<Int> = minSemitones...maxSemitones
    public static let centsPerSemitone: Float = 100.0
    public static let zero = PitchTranspose(semitones: defaultSemitones)

    /// Transposition offset in whole semitones, always clamped to `semitoneRange`.
    public let semitones: Int

    /// Creates a transposition value clamped to `semitoneRange` (`-12...12`).
    public init(semitones: Int = PitchTranspose.defaultSemitones) {
        self.semitones = Self.clamped(semitones)
    }

    /// Returns `true` when transposition is `0` semitones (unshifted and eligible for bypass).
    public var isDefault: Bool {
        semitones == Self.defaultSemitones
    }

    /// Pitch shift in cents (`semitones * 100`), matching `AVAudioUnitTimePitch.pitch`
    /// and `kNewTimePitchParam_Pitch`.
    public var cents: Float {
        Self.cents(forSemitones: semitones)
    }

    /// Equal-temperament frequency scaling ratio (`2^(semitones / 12)`).
    public var frequencyRatio: Double {
        Self.frequencyRatio(forSemitones: semitones)
    }

    /// Returns `true` when stepping down by one semitone remains within `semitoneRange`.
    public var canDecrease: Bool {
        semitones > Self.minSemitones
    }

    /// Returns `true` when stepping up by one semitone remains within `semitoneRange`.
    public var canIncrease: Bool {
        semitones < Self.maxSemitones
    }

    /// Returns a transposition value offset by `delta` semitones, safely clamped to `semitoneRange`.
    public func stepped(by delta: Int) -> PitchTranspose {
        PitchTranspose(semitones: Self.stepped(semitones, by: delta))
    }

    /// Clamps `semitones` into `semitoneRange`.
    public static func clamped(_ semitones: Int) -> Int {
        min(max(semitones, minSemitones), maxSemitones)
    }

    /// Returns `true` when `semitones` clamps to `defaultSemitones` (`0`).
    public static func isDefault(_ semitones: Int) -> Bool {
        clamped(semitones) == defaultSemitones
    }

    /// Converts `semitones` (after clamping) to cents (`semitones * 100`).
    public static func cents(forSemitones semitones: Int) -> Float {
        Float(clamped(semitones)) * centsPerSemitone
    }

    /// Steps `semitones` by `delta` with overflow protection and clamps into `semitoneRange`.
    public static func stepped(_ semitones: Int, by delta: Int) -> Int {
        let base = clamped(semitones)
        let (sum, overflow) = base.addingReportingOverflow(delta)
        if overflow {
            return delta >= 0 ? maxSemitones : minSemitones
        }
        return clamped(sum)
    }

    /// Computes the equal-temperament frequency ratio (`2^(semitones / 12)`) after clamping.
    public static func frequencyRatio(forSemitones semitones: Int) -> Double {
        pow(2.0, Double(clamped(semitones)) / 12.0)
    }

    public static func < (lhs: PitchTranspose, rhs: PitchTranspose) -> Bool {
        lhs.semitones < rhs.semitones
    }
}
