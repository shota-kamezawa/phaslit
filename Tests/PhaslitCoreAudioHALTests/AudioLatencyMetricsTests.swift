import CoreAudio
import Foundation
import PhaslitDSP
import Testing

@testable import PhaslitCoreAudioHAL

@Suite("AudioLatencyMetrics and AtomicLatencySnapshot Tests")
struct AudioLatencyMetricsTests {
    @Test("AtomicLatencySnapshotBox starts empty, round-trips snapshots, and stays tear-free under concurrency")
    func atomicLatencySnapshotRoundTripAndConcurrency() async {
        let box = AtomicLatencySnapshotBox()
        #expect(box.tryLoad() == nil)

        box.store(ioDeltaFrames: 1096.0, sampleRate: 48_000.0, ioBufferFrames: 512, valid: true)
        let loaded = box.tryLoad()
        #expect(
            loaded
                == MeasuredIOLatencySnapshot(
                    ioDeltaFrames: 1096.0,
                    sampleRate: 48_000.0,
                    ioBufferFrames: 512
                )
        )

        // Marking invalid clears reported measurement.
        box.store(ioDeltaFrames: 0.0, sampleRate: 48_000.0, ioBufferFrames: 0, valid: false)
        #expect(box.tryLoad() == nil)

        // Concurrent producer & consumer must never observe torn delta/buffer/rate combinations.
        box.store(ioDeltaFrames: 1096.0, sampleRate: 48_000.0, ioBufferFrames: 512, valid: true)
        let writer = Task.detached {
            for index in 1...10_000 {
                let isEven = (index % 2) == 0
                let delta = isEven ? 1096.0 : 584.0
                let rate = isEven ? 48_000.0 : 96_000.0
                let frames: UInt32 = isEven ? 512 : 256
                box.store(ioDeltaFrames: delta, sampleRate: rate, ioBufferFrames: frames, valid: true)
            }
        }
        await Task.yield()

        var observedSnapshots = 0
        for _ in 0..<5_000 {
            if let snapshot = box.tryLoad() {
                observedSnapshots += 1
                let matchesEven =
                    snapshot.ioDeltaFrames == 1096.0
                    && snapshot.sampleRate == 48_000.0
                    && snapshot.ioBufferFrames == 512
                let matchesOdd =
                    snapshot.ioDeltaFrames == 584.0
                    && snapshot.sampleRate == 96_000.0
                    && snapshot.ioBufferFrames == 256
                #expect(matchesEven || matchesOdd, "Observed torn snapshot: \(snapshot)")
            }
        }
        await writer.value
        if let finalSnapshot = box.tryLoad() {
            observedSnapshots += 1
            #expect(finalSnapshot.ioDeltaFrames == 1096.0)
            #expect(finalSnapshot.sampleRate == 48_000.0)
            #expect(finalSnapshot.ioBufferFrames == 512)
        }
        #expect(observedSnapshots > 0)
    }

    @Test("Live capture latency calculator matches calibrated Core Audio formula without double-counting")
    func liveCaptureLatencyCalculation() {
        // Real hardware calibration reference (Built-in Speaker @ 48 kHz):
        // buffer=512, inSafety=24, outSafety=48, outDeviceLat=69, outStreamLat=425.
        let halInfo = CoreAudioDeviceLatencyInfo(
            sampleRate: 48_000.0,
            bufferFrameSize: 512,
            inputDeviceLatency: 0,
            inputSafetyOffset: 24,
            inputStreamLatency: 0,
            outputDeviceLatency: 69,
            outputSafetyOffset: 48,
            outputStreamLatency: 425
        )

        // Fallback before first IOProc callback: 2*512 + 24 + 48 = 1096 frames.
        let estimated = AudioLatencyCalculator.liveCaptureMetrics(
            fftSize: DSPFFTPreset.standard.fftSize,
            sampleRate: 48_000.0,
            halInfo: halInfo,
            measuredSnapshot: nil
        )
        #expect(!estimated.isMeasured)
        #expect(abs(estimated.dspLatencySeconds - (2048.0 / 48_000.0)) < 1e-9)
        #expect(abs(estimated.audioIOBufferLatencySeconds - (1096.0 / 48_000.0)) < 1e-9)
        #expect(abs(estimated.outputDeviceLatencySeconds - (494.0 / 48_000.0)) < 1e-9)
        #expect(abs(estimated.totalAddedLatencySeconds - (3144.0 / 48_000.0)) < 1e-9)
        #expect(estimated.ioBufferFrameSize == 512)

        // Measured snapshot from IOProc matches estimated value exactly on calibrated hardware.
        let measured = AudioLatencyCalculator.liveCaptureMetrics(
            fftSize: DSPFFTPreset.standard.fftSize,
            sampleRate: 48_000.0,
            halInfo: halInfo,
            measuredSnapshot: MeasuredIOLatencySnapshot(
                ioDeltaFrames: 1096.0,
                sampleRate: 48_000.0,
                ioBufferFrames: 512
            )
        )
        #expect(measured.isMeasured)
        #expect(abs(measured.totalAddedLatencySeconds - estimated.totalAddedLatencySeconds) < 1e-9)
        #expect(
            abs(
                measured.estimatedEndToEndLatencySeconds
                    - (measured.totalAddedLatencySeconds + measured.outputDeviceLatencySeconds)
            ) < 1e-9
        )

        // Switching FFT 2048 -> 1024 lowers total added latency by ~21.33 ms at 48 kHz.
        let lowLatency = AudioLatencyCalculator.liveCaptureMetrics(
            fftSize: DSPFFTPreset.lowLatency.fftSize,
            sampleRate: 48_000.0,
            halInfo: halInfo,
            measuredSnapshot: MeasuredIOLatencySnapshot(
                ioDeltaFrames: 1096.0,
                sampleRate: 48_000.0,
                ioBufferFrames: 512
            )
        )
        let deltaMs = (measured.totalAddedLatencySeconds - lowLatency.totalAddedLatencySeconds) * 1_000.0
        #expect(abs(deltaMs - 21.333_333) < 1e-3)
        #expect(abs(lowLatency.audioIOBufferLatencySeconds - measured.audioIOBufferLatencySeconds) < 1e-9)

        // Sample rate change (48 kHz -> 96 kHz) halves time-domain latency for identical frame counts.
        let highRate = AudioLatencyCalculator.liveCaptureMetrics(
            fftSize: DSPFFTPreset.standard.fftSize,
            sampleRate: 96_000.0,
            halInfo: halInfo,
            measuredSnapshot: MeasuredIOLatencySnapshot(
                ioDeltaFrames: 1096.0,
                sampleRate: 96_000.0,
                ioBufferFrames: 512
            )
        )
        #expect(abs(highRate.totalAddedLatencySeconds - measured.totalAddedLatencySeconds * 0.5) < 1e-9)

        // Invalid sample rate yields safe zero metrics without NaN.
        let invalid = AudioLatencyCalculator.liveCaptureMetrics(
            fftSize: 2048,
            sampleRate: 0,
            halInfo: CoreAudioDeviceLatencyInfo(sampleRate: 0),
            measuredSnapshot: nil
        )
        #expect(invalid.totalAddedLatencySeconds == 0)
        #expect(!invalid.isMeasured)
        #expect(!invalid.isPitchShiftActive)
        #expect(invalid.pitchShiftLatencySeconds == 0)
    }

    @Test("Live capture latency tracks active pitch-shift delay, zeroes bypassed state, and clamps invalid values")
    func liveCapturePitchShiftLatencyCalculation() {
        let halInfo = CoreAudioDeviceLatencyInfo(
            sampleRate: 48_000.0,
            bufferFrameSize: 512,
            inputDeviceLatency: 0,
            inputSafetyOffset: 24,
            inputStreamLatency: 0,
            outputDeviceLatency: 69,
            outputSafetyOffset: 48,
            outputStreamLatency: 425
        )
        let measuredSnapshot = MeasuredIOLatencySnapshot(
            ioDeltaFrames: 1096.0,
            sampleRate: 48_000.0,
            ioBufferFrames: 512
        )
        let pitchShiftDelay = 4096.0 / 48_000.0

        // Bypassed pitch shift must contribute 0 even when configured lookahead latency is non-zero.
        let bypassed = AudioLatencyCalculator.liveCaptureMetrics(
            fftSize: 2048,
            sampleRate: 48_000.0,
            halInfo: halInfo,
            measuredSnapshot: measuredSnapshot,
            pitchShiftLatencySeconds: pitchShiftDelay,
            isPitchShiftActive: false
        )
        #expect(!bypassed.isPitchShiftActive)
        #expect(bypassed.pitchShiftLatencySeconds == 0)
        #expect(abs(bypassed.totalAddedLatencySeconds - (3144.0 / 48_000.0)) < 1e-9)
        #expect(abs(bypassed.estimatedEndToEndLatencySeconds - (3638.0 / 48_000.0)) < 1e-9)

        // Active pitch shift adds its lookahead delay to total added and end-to-end latency.
        let active = AudioLatencyCalculator.liveCaptureMetrics(
            fftSize: 2048,
            sampleRate: 48_000.0,
            halInfo: halInfo,
            measuredSnapshot: measuredSnapshot,
            pitchShiftLatencySeconds: pitchShiftDelay,
            isPitchShiftActive: true
        )
        #expect(active.isPitchShiftActive)
        #expect(abs(active.pitchShiftLatencySeconds - pitchShiftDelay) < 1e-9)
        #expect(abs(active.totalAddedLatencySeconds - (bypassed.totalAddedLatencySeconds + pitchShiftDelay)) < 1e-9)
        #expect(
            abs(
                active.estimatedEndToEndLatencySeconds
                    - (bypassed.estimatedEndToEndLatencySeconds + pitchShiftDelay)
            ) < 1e-9
        )

        // Negative, NaN, and infinite pitch-shift latencies clamp safely to 0.
        for badValue in [-0.05, Double.nan, Double.infinity, -Double.infinity] {
            let sanitized = AudioLatencyCalculator.liveCaptureMetrics(
                fftSize: 2048,
                sampleRate: 48_000.0,
                halInfo: halInfo,
                measuredSnapshot: measuredSnapshot,
                pitchShiftLatencySeconds: badValue,
                isPitchShiftActive: true
            )
            #expect(sanitized.isPitchShiftActive)
            #expect(sanitized.pitchShiftLatencySeconds == 0)
            #expect(sanitized.totalAddedLatencySeconds.isFinite)
            #expect(abs(sanitized.totalAddedLatencySeconds - bypassed.totalAddedLatencySeconds) < 1e-9)
        }

        // Invalid sample rate yields safe zero metrics even when pitch shift is marked active.
        let invalidRate = AudioLatencyCalculator.liveCaptureMetrics(
            fftSize: 2048,
            sampleRate: 0,
            halInfo: CoreAudioDeviceLatencyInfo(sampleRate: 0),
            measuredSnapshot: nil,
            pitchShiftLatencySeconds: pitchShiftDelay,
            isPitchShiftActive: true
        )
        #expect(!invalidRate.isPitchShiftActive)
        #expect(invalidRate.pitchShiftLatencySeconds == 0)
        #expect(invalidRate.totalAddedLatencySeconds == 0)

        // Direct initializer keeps default compatibility and sanitizes bypassed/invalid pitch-shift values.
        let directBypassed = LiveCaptureLatencyMetrics(
            dspLatencySeconds: 2048.0 / 48_000.0,
            audioIOBufferLatencySeconds: 1096.0 / 48_000.0,
            outputDeviceLatencySeconds: 494.0 / 48_000.0,
            sampleRate: 48_000.0,
            fftSize: 2048,
            ioBufferFrameSize: 512,
            isMeasured: true,
            pitchShiftLatencySeconds: pitchShiftDelay,
            isPitchShiftActive: false
        )
        #expect(!directBypassed.isPitchShiftActive)
        #expect(directBypassed.pitchShiftLatencySeconds == 0)
    }

    @Test("File playback latency calculator zeroes bypassed TimePitch and tracks active speed changes")
    func filePlaybackLatencyCalculation() {
        let dsp2048 = 2048.0 / 48_000.0
        let dsp1024 = 1024.0 / 48_000.0

        // Bypassed TimePitch (1.0x) must contribute 0 even when AVAudioUnitTimePitch reports 85.3 ms.
        let normalSpeed = AudioLatencyCalculator.filePlaybackMetrics(
            fftSize: 2048,
            sampleRate: 48_000.0,
            dspLatencySeconds: dsp2048,
            timePitchLatencySeconds: 0.085_333,
            isTimePitchBypassed: true,
            outputPresentationLatencySeconds: 0.001_437_5
        )
        #expect(!normalSpeed.isTimePitchActive)
        #expect(normalSpeed.timePitchLatencySeconds == 0.0)
        #expect(abs(normalSpeed.totalOutputLatencySeconds - (dsp2048 + 0.001_437_5)) < 1e-9)

        // Active variable speed (0.75x) adds TimePitch lookahead latency.
        let slowed = AudioLatencyCalculator.filePlaybackMetrics(
            fftSize: 2048,
            sampleRate: 48_000.0,
            dspLatencySeconds: dsp2048,
            timePitchLatencySeconds: 0.099_555,
            isTimePitchBypassed: false,
            outputPresentationLatencySeconds: 0.001_437_5
        )
        #expect(slowed.isTimePitchActive)
        #expect(abs(slowed.timePitchLatencySeconds - 0.099_555) < 1e-9)
        #expect(abs(slowed.totalOutputLatencySeconds - (dsp2048 + 0.099_555 + 0.001_437_5)) < 1e-9)

        // Switching to FFT 1024 reduces total output latency by ~21.33 ms.
        let lowLatency = AudioLatencyCalculator.filePlaybackMetrics(
            fftSize: 1024,
            sampleRate: 48_000.0,
            dspLatencySeconds: dsp1024,
            timePitchLatencySeconds: 0.085_333,
            isTimePitchBypassed: true,
            outputPresentationLatencySeconds: 0.001_437_5
        )
        let deltaMs = (normalSpeed.totalOutputLatencySeconds - lowLatency.totalOutputLatencySeconds) * 1_000.0
        #expect(abs(deltaMs - 21.333_333) < 1e-3)

        // Unified enum exposes consistent primary latency helpers.
        let wrapped = AudioLatencyMetrics.filePlayback(lowLatency)
        #expect(wrapped.fftSize == 1024)
        #expect(wrapped.sampleRate == 48_000.0)
        #expect(abs(wrapped.primaryLatencySeconds - lowLatency.totalOutputLatencySeconds) < 1e-9)
        #expect(abs(wrapped.primaryLatencyMilliseconds - lowLatency.totalOutputLatencySeconds * 1_000.0) < 1e-6)
    }

    @Test("CoreAudioHAL latency property helpers handle invalid object IDs safely")
    func coreAudioHALLatencyQueriesHandleUnknownObjects() {
        let invalidID = AudioDeviceID(kAudioObjectUnknown)
        #expect(CoreAudioHAL.bufferFrameSize(for: invalidID) == nil)
        #expect(CoreAudioHAL.deviceLatency(for: invalidID, scope: kAudioDevicePropertyScopeOutput) == nil)
        #expect(CoreAudioHAL.safetyOffset(for: invalidID, scope: kAudioDevicePropertyScopeOutput) == nil)
        #expect(CoreAudioHAL.streamLatency(for: invalidID) == nil)
        #expect(CoreAudioHAL.maxStreamLatency(for: invalidID, scope: kAudioDevicePropertyScopeOutput) == 0)

        let info = CoreAudioHAL.deviceLatencyInfo(for: invalidID, fallbackSampleRate: 48_000.0)
        #expect(info.sampleRate == 48_000.0)
        #expect(info.bufferFrameSize == 0)
        #expect(info.outputDeviceLatency == 0)
        #expect(info.outputStreamLatency == 0)
    }

    @Test("CoreAudioHAL buffer frame size range normalization, clamping, and unknown-device safety")
    func coreAudioHALBufferFrameSizeHelpers() {
        // Standard hardware range.
        let standard = CoreAudioHAL.normalizedBufferFrameSizeRange(
            from: AudioValueRange(mMinimum: 32.0, mMaximum: 4096.0)
        )
        #expect(standard == 32...4096)

        // Fractional bounds round inward to valid integer frame counts.
        let fractional = CoreAudioHAL.normalizedBufferFrameSizeRange(
            from: AudioValueRange(mMinimum: 64.2, mMaximum: 511.9)
        )
        #expect(fractional == 65...511)

        // Degenerate / invalid ranges return nil.
        #expect(
            CoreAudioHAL.normalizedBufferFrameSizeRange(
                from: AudioValueRange(mMinimum: 0.0, mMaximum: 512.0)
            ) == nil
        )
        #expect(
            CoreAudioHAL.normalizedBufferFrameSizeRange(
                from: AudioValueRange(mMinimum: 512.0, mMaximum: 128.0)
            ) == nil
        )
        #expect(
            CoreAudioHAL.normalizedBufferFrameSizeRange(
                from: AudioValueRange(mMinimum: .nan, mMaximum: 512.0)
            ) == nil
        )
        #expect(
            CoreAudioHAL.normalizedBufferFrameSizeRange(
                from: AudioValueRange(mMinimum: 64.0, mMaximum: .infinity)
            ) == nil
        )
        #expect(
            CoreAudioHAL.normalizedBufferFrameSizeRange(
                from: AudioValueRange(mMinimum: 64.2, mMaximum: 64.8)
            ) == nil
        )

        // Clamping presets against narrower hardware ranges.
        let narrowRange: ClosedRange<UInt32> = 128...256
        #expect(CoreAudioHAL.clampedBufferFrameSize(64, within: narrowRange) == 128)
        #expect(CoreAudioHAL.clampedBufferFrameSize(128, within: narrowRange) == 128)
        #expect(CoreAudioHAL.clampedBufferFrameSize(256, within: narrowRange) == 256)
        #expect(CoreAudioHAL.clampedBufferFrameSize(512, within: narrowRange) == 256)
        #expect(CoreAudioHAL.clampedBufferFrameSize(0, within: nil) == 1)
        #expect(CoreAudioHAL.clampedBufferFrameSize(128, within: nil) == 128)

        // Unknown Core Audio device ID fails gracefully.
        let invalidID = AudioDeviceID(kAudioObjectUnknown)
        #expect(CoreAudioHAL.bufferFrameSizeRange(for: invalidID) == nil)
        #expect(!CoreAudioHAL.isBufferFrameSizeSettable(for: invalidID))
        #expect(throws: AudioCaptureError.self) {
            try CoreAudioHAL.setBufferFrameSize(128, for: invalidID)
        }
        #expect(throws: AudioCaptureError.self) {
            try CoreAudioHAL.setBufferFrameSize(0, for: invalidID)
        }
    }

    @Test("InputMonitorLatencyMetrics computes single-device round-trip latency with measured and HAL fallback")
    func inputMonitorSingleDeviceLatencyCalculation() {
        // USB audio interface full-duplex @ 48 kHz, buffer=128:
        // inDev=40, inStream=20, inSafety=16, outDev=48, outStream=24, outSafety=16.
        let halInfo = CoreAudioDeviceLatencyInfo(
            sampleRate: 48_000.0,
            bufferFrameSize: 128,
            inputDeviceLatency: 40,
            inputSafetyOffset: 16,
            inputStreamLatency: 20,
            outputDeviceLatency: 48,
            outputSafetyOffset: 16,
            outputStreamLatency: 24
        )

        // HAL fallback: IO = 2*128 + 16 + 16 = 288 frames; inputHW = 60; outputHW = 72; total = 420 frames (8.75 ms).
        let estimated = AudioLatencyCalculator.inputMonitorMetrics(
            sampleRate: 48_000.0,
            halInfo: halInfo,
            isAggregateDevice: false,
            measuredSnapshot: nil
        )
        #expect(!estimated.isMeasured)
        #expect(!estimated.isAggregateDevice)
        #expect(estimated.sampleRate == 48_000.0)
        #expect(estimated.ioBufferFrameSize == 128)
        #expect(abs(estimated.inputDeviceLatencySeconds - (60.0 / 48_000.0)) < 1e-9)
        #expect(abs(estimated.audioIOBufferLatencySeconds - (288.0 / 48_000.0)) < 1e-9)
        #expect(abs(estimated.outputDeviceLatencySeconds - (72.0 / 48_000.0)) < 1e-9)
        #expect(abs(estimated.totalRoundTripLatencySeconds - (420.0 / 48_000.0)) < 1e-9)
        #expect(abs(estimated.totalRoundTripLatencyMilliseconds - 8.75) < 1e-6)
        #expect(abs(estimated.inputDeviceLatencyMilliseconds - 1.25) < 1e-6)
        #expect(abs(estimated.audioIOBufferLatencyMilliseconds - 6.0) < 1e-6)
        #expect(abs(estimated.outputDeviceLatencyMilliseconds - 1.5) < 1e-6)

        // Live IOProc measurement replaces the I/O cycle segment without double-counting hardware latency.
        let measured = AudioLatencyCalculator.inputMonitorMetrics(
            sampleRate: 48_000.0,
            halInfo: halInfo,
            isAggregateDevice: false,
            measuredSnapshot: MeasuredIOLatencySnapshot(
                ioDeltaFrames: 272.0,
                sampleRate: 48_000.0,
                ioBufferFrames: 128
            )
        )
        #expect(measured.isMeasured)
        #expect(!measured.isAggregateDevice)
        #expect(abs(measured.inputDeviceLatencySeconds - (60.0 / 48_000.0)) < 1e-9)
        #expect(abs(measured.audioIOBufferLatencySeconds - (272.0 / 48_000.0)) < 1e-9)
        #expect(abs(measured.outputDeviceLatencySeconds - (72.0 / 48_000.0)) < 1e-9)
        #expect(abs(measured.totalRoundTripLatencySeconds - (404.0 / 48_000.0)) < 1e-9)

        // Changing sample rate (48 kHz -> 96 kHz) halves time-domain latency in single-device mode.
        let doubledRate = AudioLatencyCalculator.inputMonitorMetrics(
            sampleRate: 96_000.0,
            halInfo: halInfo,
            isAggregateDevice: false,
            measuredSnapshot: MeasuredIOLatencySnapshot(
                ioDeltaFrames: 272.0,
                sampleRate: 96_000.0,
                ioBufferFrames: 128
            )
        )
        #expect(abs(doubledRate.totalRoundTripLatencySeconds - measured.totalRoundTripLatencySeconds * 0.5) < 1e-9)
    }

    @Test("InputMonitorLatencyMetrics computes Private Aggregate Device latency with sub-device rates and fallback")
    func inputMonitorAggregateDeviceLatencyCalculation() {
        // Cross-device Private Aggregate Device:
        // Input: USB guitar interface @ 44.1 kHz (inDev=44, inStream=0, inSafety=22)
        // Output: Built-in Speakers @ 48 kHz (outDev=69, outStream=425, outSafety=48)
        // Aggregate device @ 48 kHz, buffer=64, aggregate safety offsets in=32, out=48.
        let aggregateInfo = CoreAudioDeviceLatencyInfo(
            sampleRate: 48_000.0,
            bufferFrameSize: 64,
            inputDeviceLatency: 999,
            inputSafetyOffset: 32,
            inputStreamLatency: 999,
            outputDeviceLatency: 0,
            outputSafetyOffset: 48,
            outputStreamLatency: 0
        )
        let inputInfo = CoreAudioDeviceLatencyInfo(
            sampleRate: 44_100.0,
            bufferFrameSize: 64,
            inputDeviceLatency: 44,
            inputSafetyOffset: 22,
            inputStreamLatency: 0,
            outputDeviceLatency: 0,
            outputSafetyOffset: 0,
            outputStreamLatency: 0
        )
        let outputInfo = CoreAudioDeviceLatencyInfo(
            sampleRate: 48_000.0,
            bufferFrameSize: 64,
            inputDeviceLatency: 0,
            inputSafetyOffset: 0,
            inputStreamLatency: 0,
            outputDeviceLatency: 69,
            outputSafetyOffset: 48,
            outputStreamLatency: 425
        )

        // Sub-device latencies take precedence over unrelated aggregate input latency (999) and use sub-device rates.
        let estimated = AudioLatencyCalculator.inputMonitorMetrics(
            sampleRate: 48_000.0,
            aggregateHALInfo: aggregateInfo,
            inputDeviceHALInfo: inputInfo,
            outputDeviceHALInfo: outputInfo,
            measuredSnapshot: nil
        )
        #expect(!estimated.isMeasured)
        #expect(estimated.isAggregateDevice)
        #expect(estimated.ioBufferFrameSize == 64)
        #expect(abs(estimated.inputDeviceLatencySeconds - (44.0 / 44_100.0)) < 1e-9)
        #expect(abs(estimated.outputDeviceLatencySeconds - (494.0 / 48_000.0)) < 1e-9)
        let expectedFallbackIO = (128.0 / 48_000.0) + max(32.0 / 48_000.0, 22.0 / 44_100.0) + (48.0 / 48_000.0)
        #expect(abs(estimated.audioIOBufferLatencySeconds - expectedFallbackIO) < 1e-9)

        // Measured snapshot reflects actual aggregate timestamp delta (including drift-compensation buffering).
        let measured = AudioLatencyCalculator.inputMonitorMetrics(
            sampleRate: 48_000.0,
            aggregateHALInfo: aggregateInfo,
            inputDeviceHALInfo: inputInfo,
            outputDeviceHALInfo: outputInfo,
            measuredSnapshot: MeasuredIOLatencySnapshot(
                ioDeltaFrames: 240.0,
                sampleRate: 48_000.0,
                ioBufferFrames: 64
            )
        )
        #expect(measured.isMeasured)
        #expect(measured.isAggregateDevice)
        #expect(abs(measured.audioIOBufferLatencySeconds - (240.0 / 48_000.0)) < 1e-9)
        #expect(
            abs(
                measured.totalRoundTripLatencySeconds
                    - (44.0 / 44_100.0 + 240.0 / 48_000.0 + 494.0 / 48_000.0)
            ) < 1e-9
        )

        // When sub-device latencies are zero, aggregate device latencies act as fallback.
        let aggregateFallback = AudioLatencyCalculator.inputMonitorMetrics(
            sampleRate: 48_000.0,
            aggregateHALInfo: CoreAudioDeviceLatencyInfo(
                sampleRate: 48_000.0,
                bufferFrameSize: 128,
                inputDeviceLatency: 30,
                inputSafetyOffset: 10,
                inputStreamLatency: 18,
                outputDeviceLatency: 40,
                outputSafetyOffset: 12,
                outputStreamLatency: 20
            ),
            inputDeviceHALInfo: CoreAudioDeviceLatencyInfo(sampleRate: 48_000.0),
            outputDeviceHALInfo: CoreAudioDeviceLatencyInfo(sampleRate: 48_000.0),
            measuredSnapshot: nil
        )
        #expect(abs(aggregateFallback.inputDeviceLatencySeconds - (48.0 / 48_000.0)) < 1e-9)
        #expect(abs(aggregateFallback.outputDeviceLatencySeconds - (60.0 / 48_000.0)) < 1e-9)
    }

    @Test("InputMonitorLatencyMetrics handles invalid sample rates and non-finite/negative measurements safely")
    func inputMonitorLatencyInvalidValuesTolerance() {
        let zeroRate = AudioLatencyCalculator.inputMonitorMetrics(
            sampleRate: 0,
            halInfo: CoreAudioDeviceLatencyInfo(sampleRate: 0, bufferFrameSize: 128),
            isAggregateDevice: false,
            measuredSnapshot: nil
        )
        #expect(zeroRate.totalRoundTripLatencySeconds == 0)
        #expect(zeroRate.sampleRate == 0)
        #expect(zeroRate.ioBufferFrameSize == 128)
        #expect(!zeroRate.isMeasured)

        let nanRateAggregate = AudioLatencyCalculator.inputMonitorMetrics(
            sampleRate: .nan,
            aggregateHALInfo: CoreAudioDeviceLatencyInfo(sampleRate: -48_000.0, bufferFrameSize: 256),
            inputDeviceHALInfo: CoreAudioDeviceLatencyInfo(sampleRate: .infinity),
            outputDeviceHALInfo: CoreAudioDeviceLatencyInfo(sampleRate: 0),
            measuredSnapshot: nil
        )
        #expect(nanRateAggregate.totalRoundTripLatencySeconds == 0)
        #expect(nanRateAggregate.sampleRate == 0)
        #expect(nanRateAggregate.ioBufferFrameSize == 256)
        #expect(nanRateAggregate.isAggregateDevice)
        #expect(!nanRateAggregate.isMeasured)

        // Negative or NaN measured ioDeltaFrames safely falls back to HAL estimate.
        let halInfo = CoreAudioDeviceLatencyInfo(
            sampleRate: 48_000.0,
            bufferFrameSize: 128,
            inputDeviceLatency: 10,
            inputSafetyOffset: 8,
            inputStreamLatency: 0,
            outputDeviceLatency: 20,
            outputSafetyOffset: 8,
            outputStreamLatency: 0
        )
        let negativeMeasured = AudioLatencyCalculator.inputMonitorMetrics(
            sampleRate: 48_000.0,
            halInfo: halInfo,
            measuredSnapshot: MeasuredIOLatencySnapshot(
                ioDeltaFrames: -50.0,
                sampleRate: 48_000.0,
                ioBufferFrames: 128
            )
        )
        #expect(!negativeMeasured.isMeasured)
        #expect(abs(negativeMeasured.audioIOBufferLatencySeconds - (272.0 / 48_000.0)) < 1e-9)

        let nanMeasured = AudioLatencyCalculator.inputMonitorMetrics(
            sampleRate: 48_000.0,
            halInfo: halInfo,
            measuredSnapshot: MeasuredIOLatencySnapshot(
                ioDeltaFrames: .nan,
                sampleRate: 48_000.0,
                ioBufferFrames: 0
            )
        )
        #expect(!nanMeasured.isMeasured)
        #expect(nanMeasured.ioBufferFrameSize == 128)
        #expect(nanMeasured.totalRoundTripLatencySeconds.isFinite)
    }
}
