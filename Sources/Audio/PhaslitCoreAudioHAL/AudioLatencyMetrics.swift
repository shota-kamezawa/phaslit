import CPhaslitAtomics
import Foundation

/// Snapshot of Core Audio HAL buffering and latency properties for a single device (typically the
/// temporary Aggregate Device combining the Process Tap input and hardware output sub-device).
package struct CoreAudioDeviceLatencyInfo: Equatable, Sendable {
    package let sampleRate: Double
    package let bufferFrameSize: UInt32
    package let inputDeviceLatency: UInt32
    package let inputSafetyOffset: UInt32
    package let inputStreamLatency: UInt32
    package let outputDeviceLatency: UInt32
    package let outputSafetyOffset: UInt32
    package let outputStreamLatency: UInt32

    package init(
        sampleRate: Double,
        bufferFrameSize: UInt32 = 0,
        inputDeviceLatency: UInt32 = 0,
        inputSafetyOffset: UInt32 = 0,
        inputStreamLatency: UInt32 = 0,
        outputDeviceLatency: UInt32 = 0,
        outputSafetyOffset: UInt32 = 0,
        outputStreamLatency: UInt32 = 0
    ) {
        self.sampleRate = sampleRate
        self.bufferFrameSize = bufferFrameSize
        self.inputDeviceLatency = inputDeviceLatency
        self.inputSafetyOffset = inputSafetyOffset
        self.inputStreamLatency = inputStreamLatency
        self.outputDeviceLatency = outputDeviceLatency
        self.outputSafetyOffset = outputSafetyOffset
        self.outputStreamLatency = outputStreamLatency
    }
}

/// Measured I/O latency snapshot published wait-free from the real-time Core Audio IOProc.
package struct MeasuredIOLatencySnapshot: Equatable, Sendable {
    /// Timestamp delta `inOutputTime.mSampleTime - inInputTime.mSampleTime` in frames.
    package let ioDeltaFrames: Double
    /// Sample rate in Hz at which the IOProc is running.
    package let sampleRate: Double
    /// Callback render frame count observed in the IOProc.
    package let ioBufferFrames: UInt32

    package init(ioDeltaFrames: Double, sampleRate: Double, ioBufferFrames: UInt32) {
        self.ioDeltaFrames = ioDeltaFrames
        self.sampleRate = sampleRate
        self.ioBufferFrames = ioBufferFrames
    }
}

/// Heap-allocated wait-free seqlock box bridging real-time IOProc latency measurements to control threads.
///
/// The render context holds only the raw `pointer`; the owning session keeps this box alive until
/// after `AudioDeviceStop` completes.
package final class AtomicLatencySnapshotBox: @unchecked Sendable {
    package let pointer: UnsafeMutablePointer<PhaslitAtomicLatencySnapshot>

    package init() {
        pointer = UnsafeMutablePointer<PhaslitAtomicLatencySnapshot>.allocate(capacity: 1)
        phaslit_atomic_latency_init(pointer)
    }

    deinit {
        pointer.deallocate()
    }

    /// Publishes a new measured I/O latency snapshot wait-free (safe to call on the audio thread).
    package func store(
        ioDeltaFrames: Double,
        sampleRate: Double,
        ioBufferFrames: UInt32,
        valid: Bool = true
    ) {
        phaslit_atomic_latency_store(pointer, ioDeltaFrames, sampleRate, ioBufferFrames, valid)
    }

    /// Attempts to load a consistent snapshot without locking. Retries up to `maxAttempts` times on a
    /// concurrent writer collision; returns `nil` if no valid measurement has been published yet.
    package func tryLoad(maxAttempts: Int = 4) -> MeasuredIOLatencySnapshot? {
        let attempts = max(1, maxAttempts)
        for _ in 0..<attempts {
            var deltaFrames: Double = 0
            var sampleRate: Double = 0
            var bufferFrames: UInt32 = 0
            var valid = false
            if phaslit_atomic_latency_try_load(
                pointer,
                &deltaFrames,
                &sampleRate,
                &bufferFrames,
                &valid
            ) {
                guard valid, deltaFrames.isFinite, deltaFrames >= 0 else {
                    return nil
                }
                return MeasuredIOLatencySnapshot(
                    ioDeltaFrames: deltaFrames,
                    sampleRate: sampleRate,
                    ioBufferFrames: bufferFrames
                )
            }
        }
        return nil
    }
}

/// Latency breakdown for live Core Audio Process Tap passthrough mode.
///
/// `totalAddedLatencySeconds` represents the additional delay introduced by routing audio through
/// Phaslit compared to unmodified direct playback
/// (`dspLatencySeconds + pitchShiftLatencySeconds + audioIOBufferLatencySeconds`).
/// Hardware/driver output device latency (`outputDeviceLatencySeconds`) is reported separately for
/// reference so it is not double-counted against direct playback.
package struct LiveCaptureLatencyMetrics: Equatable, Sendable {
    /// Algorithmic STFT / ISTFT pipeline delay in seconds (`fftSize / sampleRate`).
    package let dspLatencySeconds: TimeInterval
    /// Real-time pitch-shift stage (`NewTimePitch`) lookahead delay in seconds (`0` while bypassed).
    package let pitchShiftLatencySeconds: TimeInterval
    /// Additional Core Audio Process Tap + Aggregate Device I/O buffering delay in seconds.
    package let audioIOBufferLatencySeconds: TimeInterval
    /// Reference hardware/stream output device latency (`outputDeviceLatency + outputStreamLatency`) in seconds.
    package let outputDeviceLatencySeconds: TimeInterval
    /// Active audio sample rate in Hz.
    package let sampleRate: Double
    /// Active STFT FFT size in samples.
    package let fftSize: Int
    /// Active Core Audio I/O buffer size in frames (`0` when unavailable).
    package let ioBufferFrameSize: Int
    /// `true` when `audioIOBufferLatencySeconds` reflects live IOProc timestamp measurements;
    /// `false` when computed from initial HAL property fallback before the first callback completes.
    package let isMeasured: Bool
    /// Whether the real-time pitch-shift stage is currently active (enabled / not bypassed).
    package let isPitchShiftActive: Bool

    package init(
        dspLatencySeconds: TimeInterval,
        audioIOBufferLatencySeconds: TimeInterval,
        outputDeviceLatencySeconds: TimeInterval,
        sampleRate: Double,
        fftSize: Int,
        ioBufferFrameSize: Int,
        isMeasured: Bool,
        pitchShiftLatencySeconds: TimeInterval = 0,
        isPitchShiftActive: Bool = false
    ) {
        self.dspLatencySeconds = dspLatencySeconds
        self.pitchShiftLatencySeconds =
            isPitchShiftActive && pitchShiftLatencySeconds.isFinite && pitchShiftLatencySeconds > 0
            ? pitchShiftLatencySeconds
            : 0
        self.audioIOBufferLatencySeconds = audioIOBufferLatencySeconds
        self.outputDeviceLatencySeconds = outputDeviceLatencySeconds
        self.sampleRate = sampleRate
        self.fftSize = fftSize
        self.ioBufferFrameSize = ioBufferFrameSize
        self.isMeasured = isMeasured
        self.isPitchShiftActive = isPitchShiftActive
    }

    /// Total added latency introduced by Phaslit relative to unmodified playback.
    package var totalAddedLatencySeconds: TimeInterval {
        dspLatencySeconds + pitchShiftLatencySeconds + audioIOBufferLatencySeconds
    }

    /// Estimated end-to-end latency including hardware output device delay.
    package var estimatedEndToEndLatencySeconds: TimeInterval {
        totalAddedLatencySeconds + outputDeviceLatencySeconds
    }
}

/// Latency breakdown for local audio file playback mode (`AVAudioEngine`).
package struct FilePlaybackLatencyMetrics: Equatable, Sendable {
    /// Algorithmic STFT / ISTFT delay reported by `SpatialIsolationAudioUnit.latency` in seconds.
    package let dspLatencySeconds: TimeInterval
    /// `AVAudioUnitTimePitch` delay in seconds (`0` when bypassed at `1.0x` speed and transpose disabled).
    package let timePitchLatencySeconds: TimeInterval
    /// `AVAudioOutputNode.presentationLatency` in seconds.
    package let outputPresentationLatencySeconds: TimeInterval
    /// Active audio sample rate in Hz.
    package let sampleRate: Double
    /// Active STFT FFT size in samples.
    package let fftSize: Int
    /// Whether `AVAudioUnitTimePitch` is currently active (non-bypassed for speed or enabled pitch transposition).
    package let isTimePitchActive: Bool

    package init(
        dspLatencySeconds: TimeInterval,
        timePitchLatencySeconds: TimeInterval,
        outputPresentationLatencySeconds: TimeInterval,
        sampleRate: Double,
        fftSize: Int,
        isTimePitchActive: Bool
    ) {
        self.dspLatencySeconds = dspLatencySeconds
        self.timePitchLatencySeconds = timePitchLatencySeconds
        self.outputPresentationLatencySeconds = outputPresentationLatencySeconds
        self.sampleRate = sampleRate
        self.fftSize = fftSize
        self.isTimePitchActive = isTimePitchActive
    }

    /// Total output pipeline latency in seconds (`dsp + timePitch + outputPresentation`).
    package var totalOutputLatencySeconds: TimeInterval {
        dspLatencySeconds + timePitchLatencySeconds + outputPresentationLatencySeconds
    }
}

/// Round-trip latency breakdown for low-latency hardware input monitoring
/// (physical input jack to physical output jack, without STFT DSP delay).
///
/// `totalRoundTripLatencySeconds` sums the three non-overlapping segments along the signal path:
/// - `inputDeviceLatencySeconds`: hardware/driver input device + stream latency (`A/D + input driver`)
/// - `audioIOBufferLatencySeconds`: Core Audio I/O buffer and safety cycle
///   (`inOutputTime - inInputTime` when measured, or HAL `2 * buffer + safety` fallback)
/// - `outputDeviceLatencySeconds`: hardware/driver output device + stream latency (`output driver + D/A`)
package struct InputMonitorLatencyMetrics: Equatable, Sendable {
    /// Hardware/driver input latency (`inputDeviceLatency + inputStreamLatency`) in seconds.
    package let inputDeviceLatencySeconds: TimeInterval
    /// Core Audio I/O buffering and safety-offset cycle latency in seconds.
    package let audioIOBufferLatencySeconds: TimeInterval
    /// Hardware/driver output latency (`outputDeviceLatency + outputStreamLatency`) in seconds.
    package let outputDeviceLatencySeconds: TimeInterval
    /// Active audio sample rate in Hz.
    package let sampleRate: Double
    /// Active Core Audio I/O buffer size in frames (`0` when unavailable).
    package let ioBufferFrameSize: Int
    /// `true` when monitoring spans distinct input/output hardware devices via a Private Aggregate
    /// Device; `false` when running directly on a single full-duplex device.
    package let isAggregateDevice: Bool
    /// `true` when `audioIOBufferLatencySeconds` reflects live IOProc timestamp measurements;
    /// `false` when computed from HAL property fallback before the first callback completes.
    package let isMeasured: Bool

    package init(
        inputDeviceLatencySeconds: TimeInterval,
        audioIOBufferLatencySeconds: TimeInterval,
        outputDeviceLatencySeconds: TimeInterval,
        sampleRate: Double,
        ioBufferFrameSize: Int,
        isAggregateDevice: Bool,
        isMeasured: Bool
    ) {
        self.inputDeviceLatencySeconds = inputDeviceLatencySeconds
        self.audioIOBufferLatencySeconds = audioIOBufferLatencySeconds
        self.outputDeviceLatencySeconds = outputDeviceLatencySeconds
        self.sampleRate = sampleRate
        self.ioBufferFrameSize = max(0, ioBufferFrameSize)
        self.isAggregateDevice = isAggregateDevice
        self.isMeasured = isMeasured
    }

    /// Total physical input-to-output round-trip latency in seconds.
    package var totalRoundTripLatencySeconds: TimeInterval {
        inputDeviceLatencySeconds + audioIOBufferLatencySeconds + outputDeviceLatencySeconds
    }

    /// Total physical input-to-output round-trip latency in milliseconds.
    package var totalRoundTripLatencyMilliseconds: Double {
        totalRoundTripLatencySeconds * 1_000.0
    }

    /// Hardware/driver input latency in milliseconds.
    package var inputDeviceLatencyMilliseconds: Double {
        inputDeviceLatencySeconds * 1_000.0
    }

    /// Core Audio I/O buffer and safety-offset latency in milliseconds.
    package var audioIOBufferLatencyMilliseconds: Double {
        audioIOBufferLatencySeconds * 1_000.0
    }

    /// Hardware/driver output latency in milliseconds.
    package var outputDeviceLatencyMilliseconds: Double {
        outputDeviceLatencySeconds * 1_000.0
    }
}

/// Unified latency metrics for the currently active playback mode.
package enum AudioLatencyMetrics: Equatable, Sendable {
    case liveCapture(LiveCaptureLatencyMetrics)
    case filePlayback(FilePlaybackLatencyMetrics)

    /// Headline latency in seconds: added latency for live capture, total output latency for file playback.
    package var primaryLatencySeconds: TimeInterval {
        switch self {
        case .liveCapture(let metrics):
            return metrics.totalAddedLatencySeconds
        case .filePlayback(let metrics):
            return metrics.totalOutputLatencySeconds
        }
    }

    /// Headline latency in milliseconds.
    package var primaryLatencyMilliseconds: Double {
        primaryLatencySeconds * 1_000.0
    }

    /// Active STFT DSP delay in seconds.
    package var dspLatencySeconds: TimeInterval {
        switch self {
        case .liveCapture(let metrics):
            return metrics.dspLatencySeconds
        case .filePlayback(let metrics):
            return metrics.dspLatencySeconds
        }
    }

    /// Active sample rate in Hz.
    package var sampleRate: Double {
        switch self {
        case .liveCapture(let metrics):
            return metrics.sampleRate
        case .filePlayback(let metrics):
            return metrics.sampleRate
        }
    }

    /// Active FFT size in samples.
    package var fftSize: Int {
        switch self {
        case .liveCapture(let metrics):
            return metrics.fftSize
        case .filePlayback(let metrics):
            return metrics.fftSize
        }
    }
}

/// Pure, deterministic latency calculation helpers calibrated against macOS Core Audio HAL behavior.
///
/// On macOS Aggregate Devices backed by a Process Tap and a hardware output sub-device, the IOProc
/// timestamps satisfy:
///   `inOutputTime.mSampleTime - inInputTime.mSampleTime
///      == 2 * bufferFrameSize + inputSafetyOffset + outputSafetyOffset`
/// Because `inInputTime` and `inOutputTime` mark HAL stream boundaries (excluding hardware
/// `outputDeviceLatency` and `outputStreamLatency`), adding `fftSize` yields the exact added
/// latency relative to direct unmodified playback without double-counting safety offsets or
/// hardware output latency.
package enum AudioLatencyCalculator {
    /// Computes live capture latency metrics from FFT size, HAL properties, optional live IOProc measurement,
    /// and optional real-time pitch-shift stage lookahead latency.
    package static func liveCaptureMetrics(
        fftSize: Int,
        sampleRate: Double,
        halInfo: CoreAudioDeviceLatencyInfo,
        measuredSnapshot: MeasuredIOLatencySnapshot? = nil,
        pitchShiftLatencySeconds: TimeInterval = 0,
        isPitchShiftActive: Bool = false
    ) -> LiveCaptureLatencyMetrics {
        let resolvedRate: Double
        if let measuredRate = measuredSnapshot?.sampleRate, measuredRate.isFinite, measuredRate > 0 {
            resolvedRate = measuredRate
        } else if sampleRate.isFinite, sampleRate > 0 {
            resolvedRate = sampleRate
        } else if halInfo.sampleRate.isFinite, halInfo.sampleRate > 0 {
            resolvedRate = halInfo.sampleRate
        } else {
            resolvedRate = 0
        }

        let validFFTSize = max(0, fftSize)
        guard resolvedRate > 0 else {
            return LiveCaptureLatencyMetrics(
                dspLatencySeconds: 0,
                audioIOBufferLatencySeconds: 0,
                outputDeviceLatencySeconds: 0,
                sampleRate: 0,
                fftSize: validFFTSize,
                ioBufferFrameSize: Int(halInfo.bufferFrameSize),
                isMeasured: false,
                pitchShiftLatencySeconds: 0,
                isPitchShiftActive: false
            )
        }

        let dspLatencySeconds = Double(validFFTSize) / resolvedRate
        let extraInputLatencyFrames = Double(halInfo.inputDeviceLatency) + Double(halInfo.inputStreamLatency)

        let audioIOFrames: Double
        let resolvedBufferFrames: Int
        let isMeasured: Bool

        if let measured = measuredSnapshot, measured.ioDeltaFrames.isFinite, measured.ioDeltaFrames >= 0 {
            audioIOFrames = measured.ioDeltaFrames + extraInputLatencyFrames
            resolvedBufferFrames =
                measured.ioBufferFrames > 0 ? Int(measured.ioBufferFrames) : Int(halInfo.bufferFrameSize)
            isMeasured = true
        } else {
            audioIOFrames =
                Double(halInfo.bufferFrameSize) * 2.0
                + Double(halInfo.inputSafetyOffset)
                + Double(halInfo.outputSafetyOffset)
                + extraInputLatencyFrames
            resolvedBufferFrames = Int(halInfo.bufferFrameSize)
            isMeasured = false
        }

        let outputHardwareFrames = Double(halInfo.outputDeviceLatency) + Double(halInfo.outputStreamLatency)
        let resolvedPitchShift = isPitchShiftActive ? clampNonNegative(pitchShiftLatencySeconds) : 0.0

        return LiveCaptureLatencyMetrics(
            dspLatencySeconds: clampNonNegative(dspLatencySeconds),
            audioIOBufferLatencySeconds: clampNonNegative(audioIOFrames / resolvedRate),
            outputDeviceLatencySeconds: clampNonNegative(outputHardwareFrames / resolvedRate),
            sampleRate: resolvedRate,
            fftSize: validFFTSize,
            ioBufferFrameSize: resolvedBufferFrames,
            isMeasured: isMeasured,
            pitchShiftLatencySeconds: resolvedPitchShift,
            isPitchShiftActive: isPitchShiftActive
        )
    }

    /// Computes local file playback output latency metrics.
    ///
    /// Note that `AVAudioUnitTimePitch.latency` continues reporting its internal lookahead even when
    /// `bypass == true`, so `timePitchLatencySeconds` is explicitly zeroed while bypassed.
    package static func filePlaybackMetrics(
        fftSize: Int,
        sampleRate: Double,
        dspLatencySeconds: TimeInterval,
        timePitchLatencySeconds: TimeInterval,
        isTimePitchBypassed: Bool,
        outputPresentationLatencySeconds: TimeInterval
    ) -> FilePlaybackLatencyMetrics {
        let validRate = (sampleRate.isFinite && sampleRate > 0) ? sampleRate : 0
        let validFFTSize = max(0, fftSize)
        let resolvedDSP: TimeInterval
        if dspLatencySeconds.isFinite, dspLatencySeconds > 0 {
            resolvedDSP = dspLatencySeconds
        } else if validRate > 0, validFFTSize > 0 {
            resolvedDSP = Double(validFFTSize) / validRate
        } else {
            resolvedDSP = 0
        }

        let resolvedTimePitch = isTimePitchBypassed ? 0.0 : clampNonNegative(timePitchLatencySeconds)
        let resolvedOutput = clampNonNegative(outputPresentationLatencySeconds)

        return FilePlaybackLatencyMetrics(
            dspLatencySeconds: clampNonNegative(resolvedDSP),
            timePitchLatencySeconds: resolvedTimePitch,
            outputPresentationLatencySeconds: resolvedOutput,
            sampleRate: validRate,
            fftSize: validFFTSize,
            isTimePitchActive: !isTimePitchBypassed
        )
    }

    /// Computes hardware input monitoring round-trip latency metrics for a single full-duplex device
    /// (or pre-aggregated `CoreAudioDeviceLatencyInfo`), combining HAL hardware latency properties
    /// with live IOProc timestamp deltas (`inOutputTime - inInputTime`) or a HAL fallback estimate.
    package static func inputMonitorMetrics(
        sampleRate: Double,
        halInfo: CoreAudioDeviceLatencyInfo,
        isAggregateDevice: Bool = false,
        measuredSnapshot: MeasuredIOLatencySnapshot? = nil
    ) -> InputMonitorLatencyMetrics {
        let resolvedRate = resolveSampleRate(
            measuredSampleRate: measuredSnapshot?.sampleRate,
            preferredSampleRate: sampleRate,
            fallbackRates: [halInfo.sampleRate]
        )

        let fallbackBufferFrames = Int(halInfo.bufferFrameSize)
        guard resolvedRate > 0 else {
            return InputMonitorLatencyMetrics(
                inputDeviceLatencySeconds: 0,
                audioIOBufferLatencySeconds: 0,
                outputDeviceLatencySeconds: 0,
                sampleRate: 0,
                ioBufferFrameSize: fallbackBufferFrames,
                isAggregateDevice: isAggregateDevice,
                isMeasured: false
            )
        }

        let inputHardwareSeconds =
            (Double(halInfo.inputDeviceLatency) + Double(halInfo.inputStreamLatency)) / resolvedRate
        let outputHardwareSeconds =
            (Double(halInfo.outputDeviceLatency) + Double(halInfo.outputStreamLatency)) / resolvedRate

        let audioIOBufferSeconds: TimeInterval
        let resolvedBufferFrames: Int
        let isMeasured: Bool

        if let measured = measuredSnapshot, measured.ioDeltaFrames.isFinite, measured.ioDeltaFrames >= 0 {
            audioIOBufferSeconds = measured.ioDeltaFrames / resolvedRate
            resolvedBufferFrames =
                measured.ioBufferFrames > 0 ? Int(measured.ioBufferFrames) : fallbackBufferFrames
            isMeasured = true
        } else {
            let ioFrames =
                Double(halInfo.bufferFrameSize) * 2.0
                + Double(halInfo.inputSafetyOffset)
                + Double(halInfo.outputSafetyOffset)
            audioIOBufferSeconds = ioFrames / resolvedRate
            resolvedBufferFrames = fallbackBufferFrames
            isMeasured = false
        }

        return InputMonitorLatencyMetrics(
            inputDeviceLatencySeconds: clampNonNegative(inputHardwareSeconds),
            audioIOBufferLatencySeconds: clampNonNegative(audioIOBufferSeconds),
            outputDeviceLatencySeconds: clampNonNegative(outputHardwareSeconds),
            sampleRate: resolvedRate,
            ioBufferFrameSize: resolvedBufferFrames,
            isAggregateDevice: isAggregateDevice,
            isMeasured: isMeasured
        )
    }

    /// Computes hardware input monitoring round-trip latency metrics for a cross-device Private
    /// Aggregate Device configuration by combining aggregate I/O timing with the underlying input
    /// and output hardware sub-device latency properties.
    ///
    /// Using sub-device HAL properties avoids misattributing another sub-device's stream latency
    /// (for example, an output device's built-in microphone) when calculating hardware input/output
    /// delay, and converts sub-device frame counts using each sub-device's own sample rate when
    /// running with drift compensation across mismatched rates.
    package static func inputMonitorMetrics(
        sampleRate: Double,
        aggregateHALInfo: CoreAudioDeviceLatencyInfo,
        inputDeviceHALInfo: CoreAudioDeviceLatencyInfo,
        outputDeviceHALInfo: CoreAudioDeviceLatencyInfo,
        measuredSnapshot: MeasuredIOLatencySnapshot? = nil
    ) -> InputMonitorLatencyMetrics {
        let resolvedRate = resolveSampleRate(
            measuredSampleRate: measuredSnapshot?.sampleRate,
            preferredSampleRate: sampleRate,
            fallbackRates: [
                aggregateHALInfo.sampleRate,
                outputDeviceHALInfo.sampleRate,
                inputDeviceHALInfo.sampleRate,
            ]
        )

        let effectiveBufferFrames: UInt32
        if aggregateHALInfo.bufferFrameSize > 0 {
            effectiveBufferFrames = aggregateHALInfo.bufferFrameSize
        } else if outputDeviceHALInfo.bufferFrameSize > 0 {
            effectiveBufferFrames = outputDeviceHALInfo.bufferFrameSize
        } else {
            effectiveBufferFrames = inputDeviceHALInfo.bufferFrameSize
        }

        guard resolvedRate > 0 else {
            return InputMonitorLatencyMetrics(
                inputDeviceLatencySeconds: 0,
                audioIOBufferLatencySeconds: 0,
                outputDeviceLatencySeconds: 0,
                sampleRate: 0,
                ioBufferFrameSize: Int(effectiveBufferFrames),
                isAggregateDevice: true,
                isMeasured: false
            )
        }

        let inputRate =
            (inputDeviceHALInfo.sampleRate.isFinite && inputDeviceHALInfo.sampleRate > 0)
            ? inputDeviceHALInfo.sampleRate
            : resolvedRate
        let outputRate =
            (outputDeviceHALInfo.sampleRate.isFinite && outputDeviceHALInfo.sampleRate > 0)
            ? outputDeviceHALInfo.sampleRate
            : resolvedRate

        let subInputFrames =
            Double(inputDeviceHALInfo.inputDeviceLatency) + Double(inputDeviceHALInfo.inputStreamLatency)
        let inputHardwareSeconds: TimeInterval
        if subInputFrames > 0 {
            inputHardwareSeconds = subInputFrames / inputRate
        } else {
            inputHardwareSeconds =
                (Double(aggregateHALInfo.inputDeviceLatency) + Double(aggregateHALInfo.inputStreamLatency))
                / resolvedRate
        }

        let subOutputFrames =
            Double(outputDeviceHALInfo.outputDeviceLatency) + Double(outputDeviceHALInfo.outputStreamLatency)
        let outputHardwareSeconds: TimeInterval
        if subOutputFrames > 0 {
            outputHardwareSeconds = subOutputFrames / outputRate
        } else {
            outputHardwareSeconds =
                (Double(aggregateHALInfo.outputDeviceLatency) + Double(aggregateHALInfo.outputStreamLatency))
                / resolvedRate
        }

        let audioIOBufferSeconds: TimeInterval
        let resolvedBufferFrames: Int
        let isMeasured: Bool

        if let measured = measuredSnapshot, measured.ioDeltaFrames.isFinite, measured.ioDeltaFrames >= 0 {
            audioIOBufferSeconds = measured.ioDeltaFrames / resolvedRate
            resolvedBufferFrames =
                measured.ioBufferFrames > 0 ? Int(measured.ioBufferFrames) : Int(effectiveBufferFrames)
            isMeasured = true
        } else {
            let inputSafetySeconds = max(
                Double(aggregateHALInfo.inputSafetyOffset) / resolvedRate,
                Double(inputDeviceHALInfo.inputSafetyOffset) / inputRate
            )
            let outputSafetySeconds = max(
                Double(aggregateHALInfo.outputSafetyOffset) / resolvedRate,
                Double(outputDeviceHALInfo.outputSafetyOffset) / outputRate
            )
            audioIOBufferSeconds =
                (Double(effectiveBufferFrames) * 2.0) / resolvedRate
                + inputSafetySeconds
                + outputSafetySeconds
            resolvedBufferFrames = Int(effectiveBufferFrames)
            isMeasured = false
        }

        return InputMonitorLatencyMetrics(
            inputDeviceLatencySeconds: clampNonNegative(inputHardwareSeconds),
            audioIOBufferLatencySeconds: clampNonNegative(audioIOBufferSeconds),
            outputDeviceLatencySeconds: clampNonNegative(outputHardwareSeconds),
            sampleRate: resolvedRate,
            ioBufferFrameSize: resolvedBufferFrames,
            isAggregateDevice: true,
            isMeasured: isMeasured
        )
    }

    private static func resolveSampleRate(
        measuredSampleRate: Double?,
        preferredSampleRate: Double,
        fallbackRates: [Double]
    ) -> Double {
        if let measuredSampleRate, measuredSampleRate.isFinite, measuredSampleRate > 0 {
            return measuredSampleRate
        }
        if preferredSampleRate.isFinite, preferredSampleRate > 0 {
            return preferredSampleRate
        }
        for candidate in fallbackRates where candidate.isFinite && candidate > 0 {
            return candidate
        }
        return 0
    }

    private static func clampNonNegative(_ value: TimeInterval) -> TimeInterval {
        guard value.isFinite, value > 0 else {
            return 0
        }
        return value
    }
}
