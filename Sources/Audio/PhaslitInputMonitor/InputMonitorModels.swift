import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitLocalization

/// Input channel routing mode for hardware input monitoring.
///
/// Channel indices are 0-based internally (`0` corresponds to hardware `Ch 1`).
package enum InputMonitorChannelRouting: Hashable, Identifiable, Sendable, Codable {
    /// Extracts a single input channel and duplicates it identically to both stereo output ears.
    case mono(channelIndex: Int)
    /// Routes a pair of input channels to stereo output (`leftChannelIndex` -> L, `rightChannelIndex` -> R).
    case stereo(leftChannelIndex: Int, rightChannelIndex: Int)

    /// Hardware Ch 1 routed as dual-mono (default for guitar / microphone monitoring).
    package static let ch1Mono: InputMonitorChannelRouting = .mono(channelIndex: 0)
    /// Hardware Ch 2 routed as dual-mono.
    package static let ch2Mono: InputMonitorChannelRouting = .mono(channelIndex: 1)
    /// Hardware Ch 1-2 routed as stereo pair.
    package static let ch1And2Stereo: InputMonitorChannelRouting = .stereo(
        leftChannelIndex: 0,
        rightChannelIndex: 1
    )
    /// Default channel routing (`Ch 1 (Mono → 両耳)`).
    package static let `default`: InputMonitorChannelRouting = .ch1Mono

    package var id: String {
        switch self {
        case .mono(let channelIndex):
            return "mono-\(max(0, channelIndex))"
        case .stereo(let leftChannelIndex, let rightChannelIndex):
            return "stereo-\(max(0, leftChannelIndex))-\(max(0, rightChannelIndex))"
        }
    }

    /// Human-readable 1-based channel routing label for UI display.
    package var displayName: String {
        switch self {
        case .mono(let channelIndex):
            return PhaslitL10n.format("audio.inputMonitor.channel.mono", max(0, channelIndex) + 1)
        case .stereo(let leftChannelIndex, let rightChannelIndex):
            return PhaslitL10n.format(
                "audio.inputMonitor.channel.stereo",
                max(0, leftChannelIndex) + 1,
                max(0, rightChannelIndex) + 1
            )
        }
    }

    package var isMono: Bool {
        if case .mono = self {
            return true
        }
        return false
    }

    package var isStereo: Bool {
        if case .stereo = self {
            return true
        }
        return false
    }

    /// Returns whether all referenced channel indices fall within `0..<channelCount`.
    package func isValid(forInputChannelCount channelCount: Int) -> Bool {
        guard channelCount > 0 else {
            return false
        }
        switch self {
        case .mono(let channelIndex):
            return channelIndex >= 0 && channelIndex < channelCount
        case .stereo(let leftChannelIndex, let rightChannelIndex):
            return leftChannelIndex >= 0 && leftChannelIndex < channelCount
                && rightChannelIndex >= 0 && rightChannelIndex < channelCount
        }
    }

    /// Resolves this routing safely against an input device's available channel count.
    ///
    /// - If `channelCount <= 1`, always falls back to `Ch 1 (Mono → 両耳)`.
    /// - If a mono channel index is out of bounds, falls back to `Ch 1 (Mono → 両耳)`.
    /// - If a stereo pair references an out-of-bounds channel on a multi-channel device (`>= 2`),
    ///   falls back to `Ch 1-2 (Stereo)`.
    package func resolved(forInputChannelCount channelCount: Int) -> InputMonitorChannelRouting {
        guard channelCount > 1 else {
            return .ch1Mono
        }
        switch self {
        case .mono(let channelIndex):
            if channelIndex >= 0 && channelIndex < channelCount {
                return self
            }
            return .ch1Mono
        case .stereo(let leftChannelIndex, let rightChannelIndex):
            if leftChannelIndex >= 0 && leftChannelIndex < channelCount
                && rightChannelIndex >= 0 && rightChannelIndex < channelCount
            {
                return self
            }
            return .ch1And2Stereo
        }
    }

    /// Generates the standard ordered list of selectable channel routings for a device with `channelCount` inputs.
    ///
    /// For a 2-channel device, produces `[Ch 1 (Mono → 両耳), Ch 2 (Mono → 両耳), Ch 1-2 (Stereo)]`.
    /// For multi-channel devices, lists each individual mono channel followed by adjacent stereo pairs
    /// (`Ch 1-2`, `Ch 3-4`, ...).
    package static func availableOptions(forInputChannelCount channelCount: Int) -> [InputMonitorChannelRouting] {
        guard channelCount > 0 else {
            return []
        }

        var options: [InputMonitorChannelRouting] = []
        options.reserveCapacity(channelCount + channelCount / 2)

        for index in 0..<channelCount {
            options.append(.mono(channelIndex: index))
        }

        if channelCount >= 2 {
            var left = 0
            while left + 1 < channelCount {
                options.append(.stereo(leftChannelIndex: left, rightChannelIndex: left + 1))
                left += 2
            }
        }

        return options
    }

    // MARK: - Codable

    private enum CodingKeys: String, CodingKey {
        case kind
        case channelIndex
        case leftChannelIndex
        case rightChannelIndex
    }

    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try? container.decodeIfPresent(String.self, forKey: .kind)

        switch kind {
        case "mono":
            let index = (try? container.decodeIfPresent(Int.self, forKey: .channelIndex)) ?? 0
            self = .mono(channelIndex: max(0, index))
        case "stereo":
            let left = (try? container.decodeIfPresent(Int.self, forKey: .leftChannelIndex)) ?? 0
            let right = (try? container.decodeIfPresent(Int.self, forKey: .rightChannelIndex)) ?? 1
            self = .stereo(leftChannelIndex: max(0, left), rightChannelIndex: max(0, right))
        default:
            self = .default
        }
    }

    package func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .mono(let channelIndex):
            try container.encode("mono", forKey: .kind)
            try container.encode(max(0, channelIndex), forKey: .channelIndex)
        case .stereo(let leftChannelIndex, let rightChannelIndex):
            try container.encode("stereo", forKey: .kind)
            try container.encode(max(0, leftChannelIndex), forKey: .leftChannelIndex)
            try container.encode(max(0, rightChannelIndex), forKey: .rightChannelIndex)
        }
    }
}

/// Selectable Core Audio I/O buffer size presets for low-latency hardware input monitoring.
package enum InputMonitorBufferSize: UInt32, CaseIterable, Hashable, Identifiable, Sendable, Codable {
    case frames64 = 64
    case frames128 = 128
    case frames256 = 256
    case frames512 = 512

    /// Default I/O buffer size balancing low latency and stability (`128` samples ≈ 2.67 ms @ 48 kHz).
    package static let `default`: InputMonitorBufferSize = .frames128

    package var id: UInt32 { rawValue }

    /// Buffer size in sample frames.
    package var frameCount: Int { Int(rawValue) }

    /// Human-readable label for UI selectors.
    package var displayName: String { "\(rawValue) samples" }

    /// Duration of a single buffer in seconds at `sampleRate` Hz (`0` when `sampleRate` is invalid).
    package func durationSeconds(atSampleRate sampleRate: Double) -> TimeInterval {
        guard sampleRate.isFinite, sampleRate > 0 else {
            return 0
        }
        return Double(rawValue) / sampleRate
    }

    /// Clamps this preset's frame count into a hardware device's supported buffer frame size range.
    package func clampedFrameSize(within range: ClosedRange<UInt32>) -> UInt32 {
        min(max(rawValue, range.lowerBound), range.upperBound)
    }

    /// Returns the preset closest to `frameSize` (ties prefer the smaller buffer size).
    package static func nearest(to frameSize: UInt32) -> InputMonitorBufferSize {
        var best = InputMonitorBufferSize.frames64
        var bestDistance = absoluteDifference(best.rawValue, frameSize)
        for candidate in allCases.dropFirst() {
            let distance = absoluteDifference(candidate.rawValue, frameSize)
            if distance < bestDistance {
                best = candidate
                bestDistance = distance
            }
        }
        return best
    }

    private static func absoluteDifference(_ lhs: UInt32, _ rhs: UInt32) -> UInt32 {
        lhs >= rhs ? lhs - rhs : rhs - lhs
    }
}

/// Real-time controllable parameters for direct hardware input monitoring.
package struct InputMonitorParameters: Equatable, Sendable, Codable {
    /// Allowed linear monitor gain range (`0.0` = silence, `1.0` = unity 0 dB, `2.0` = +6 dB).
    package static let gainRange: ClosedRange<Float> = 0.0...2.0
    /// Default linear monitor gain (`1.0`, unity).
    package static let defaultGain: Float = 1.0

    /// Linear monitor output gain clamped to `gainRange`.
    package var gain: Float {
        didSet {
            gain = Self.sanitizeGain(gain)
        }
    }

    /// Selected input channel routing (`Mono → 両耳` or `Stereo`).
    package var channelRouting: InputMonitorChannelRouting

    /// When `true`, smoothly ramps monitor output to silence while continuing input level metering.
    package var isMuted: Bool

    /// Effective target gain applied on the audio thread (`0.0` when muted, otherwise `gain`).
    package var effectiveGain: Float {
        isMuted ? 0.0 : gain
    }

    package init(
        gain: Float = InputMonitorParameters.defaultGain,
        channelRouting: InputMonitorChannelRouting = .default,
        isMuted: Bool = false
    ) {
        self.gain = Self.sanitizeGain(gain)
        self.channelRouting = channelRouting
        self.isMuted = isMuted
    }

    /// Sanitizes an arbitrary gain value into `gainRange`, falling back to `defaultGain` for non-finite inputs.
    package static func sanitizeGain(_ value: Float) -> Float {
        guard value.isFinite else {
            return defaultGain
        }
        return min(max(value, gainRange.lowerBound), gainRange.upperBound)
    }

    // MARK: - Codable

    private enum CodingKeys: String, CodingKey {
        case gain
        case channelRouting
        case isMuted
    }

    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedGain: Float
        if let rawGain = try? container.decodeIfPresent(Double.self, forKey: .gain) {
            decodedGain = Float(rawGain)
        } else {
            decodedGain = Self.defaultGain
        }
        let decodedRouting =
            (try? container.decodeIfPresent(InputMonitorChannelRouting.self, forKey: .channelRouting)) ?? .default
        let decodedMuted = (try? container.decodeIfPresent(Bool.self, forKey: .isMuted)) ?? false
        self.init(gain: decodedGain, channelRouting: decodedRouting, isMuted: decodedMuted)
    }

    package func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(gain, forKey: .gain)
        try container.encode(channelRouting, forKey: .channelRouting)
        try container.encode(isMuted, forKey: .isMuted)
    }
}

/// Pre-gain input level measurement snapshot published from the real-time audio thread.
///
/// Reflects the selected input channel(s) before monitor gain attenuation so users can inspect
/// live input signal strength and clipping even while monitor volume is reduced or muted.
package struct InputMonitorLevelSnapshot: Equatable, Sendable {
    /// Default full-scale linear amplitude threshold at or above which input is flagged as clipping (`0 dBFS`).
    package static let defaultClippingThreshold: Float = 1.0
    /// Default dBFS floor returned for silence or zero-amplitude signals.
    package static let defaultFloorDecibels: Float = -96.0

    /// Silent / unmeasured snapshot.
    ///
    /// Computed rather than stored (`static let`) so real-time IOProc callers never emit a
    /// `swift_once` lazy-initialization guard.
    package static var silent: InputMonitorLevelSnapshot {
        InputMonitorLevelSnapshot(
            leftPeak: 0,
            rightPeak: 0,
            leftRMS: 0,
            rightRMS: 0,
            isClipping: false,
            frameCount: 0
        )
    }

    /// Peak linear amplitude of the left (or mono) input channel over the measured buffer.
    package let leftPeak: Float
    /// Peak linear amplitude of the right (or mono) input channel over the measured buffer.
    package let rightPeak: Float
    /// RMS linear amplitude of the left (or mono) input channel over the measured buffer.
    package let leftRMS: Float
    /// RMS linear amplitude of the right (or mono) input channel over the measured buffer.
    package let rightRMS: Float
    /// `true` when any measured input sample reached or exceeded the clipping threshold.
    package let isClipping: Bool
    /// Number of sample frames included in this measurement (`0` when no frames were processed).
    package let frameCount: Int

    package init(
        leftPeak: Float,
        rightPeak: Float,
        leftRMS: Float,
        rightRMS: Float,
        isClipping: Bool,
        frameCount: Int
    ) {
        self.leftPeak = Self.sanitizeLinearLevel(leftPeak)
        self.rightPeak = Self.sanitizeLinearLevel(rightPeak)
        self.leftRMS = Self.sanitizeLinearLevel(leftRMS)
        self.rightRMS = Self.sanitizeLinearLevel(rightRMS)
        self.isClipping = isClipping
        self.frameCount = max(0, frameCount)
    }

    /// Combined peak linear amplitude across active channels (`max(leftPeak, rightPeak)`).
    package var peak: Float {
        max(leftPeak, rightPeak)
    }

    /// Combined RMS linear amplitude across active channels (`sqrt(0.5 * (leftRMS^2 + rightRMS^2))`).
    package var rms: Float {
        let meanSquare = 0.5 * (Double(leftRMS) * Double(leftRMS) + Double(rightRMS) * Double(rightRMS))
        return Float(sqrt(meanSquare))
    }

    /// Combined peak level in dBFS, clamped at `defaultFloorDecibels`.
    package var peakDecibels: Float {
        Self.linearToDecibels(peak)
    }

    /// Combined RMS level in dBFS, clamped at `defaultFloorDecibels`.
    package var rmsDecibels: Float {
        Self.linearToDecibels(rms)
    }

    /// Left channel peak level in dBFS, clamped at `defaultFloorDecibels`.
    package var leftPeakDecibels: Float {
        Self.linearToDecibels(leftPeak)
    }

    /// Right channel peak level in dBFS, clamped at `defaultFloorDecibels`.
    package var rightPeakDecibels: Float {
        Self.linearToDecibels(rightPeak)
    }

    /// Converts a linear amplitude into dBFS, clamping silence and non-finite inputs to `floorDecibels`.
    package static func linearToDecibels(
        _ linear: Float,
        floorDecibels: Float = defaultFloorDecibels
    ) -> Float {
        let floor = floorDecibels.isFinite ? floorDecibels : defaultFloorDecibels
        guard linear.isFinite, linear > 0 else {
            return floor
        }
        let decibels = 20.0 * log10(linear)
        guard decibels.isFinite else {
            return floor
        }
        return max(floor, decibels)
    }

    private static func sanitizeLinearLevel(_ value: Float) -> Float {
        guard value.isFinite, value > 0 else {
            return 0
        }
        return value
    }
}

extension CoreAudioHAL {
    /// Applies an `InputMonitorBufferSize` preset (`64` / `128` / `256` / `512` frames), safely
    /// clamped into the device's supported range, and returns the resulting active frame size.
    @discardableResult
    package static func setBufferFrameSize(
        _ bufferSize: InputMonitorBufferSize,
        for deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) throws -> UInt32 {
        try setBufferFrameSize(bufferSize.rawValue, for: deviceID, scope: scope)
    }
}
