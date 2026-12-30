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

    // Protects fail-safe fallback contract when querying latency for a stale/disconnected AudioObjectID.
    @Test("CoreAudioHAL latency property helpers return nil/zero fallbacks for stale or unknown object IDs")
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

    struct BufferRangeNormalizationCase: Sendable, CustomTestStringConvertible {
        let label: String
        let minimum: Double
        let maximum: Double
        let expected: ClosedRange<UInt32>?

        var testDescription: String { label }
    }

    @Test(
        "CoreAudioHAL normalizes hardware buffer frame size ranges and rejects invalid or degenerate bounds",
        arguments: [
            BufferRangeNormalizationCase(
                label: "standard 32...4096", minimum: 32.0, maximum: 4096.0, expected: 32...4096),
            BufferRangeNormalizationCase(
                label: "fractional inward rounding 64.2...511.9 -> 65...511",
                minimum: 64.2,
                maximum: 511.9,
                expected: 65...511
            ),
            BufferRangeNormalizationCase(label: "zero minimum -> nil", minimum: 0.0, maximum: 512.0, expected: nil),
            BufferRangeNormalizationCase(
                label: "inverted bounds -> nil", minimum: 512.0, maximum: 128.0, expected: nil),
            BufferRangeNormalizationCase(label: "NaN minimum -> nil", minimum: .nan, maximum: 512.0, expected: nil),
            BufferRangeNormalizationCase(
                label: "infinite maximum -> nil", minimum: 64.0, maximum: .infinity, expected: nil),
            BufferRangeNormalizationCase(
                label: "fractional collapse 64.2...64.8 -> nil", minimum: 64.2, maximum: 64.8, expected: nil),
            BufferRangeNormalizationCase(
                label: "minimum above UInt32.max -> nil",
                minimum: Double(UInt32.max) + 10.0,
                maximum: Double(UInt32.max) + 100.0,
                expected: nil
            ),
            BufferRangeNormalizationCase(
                label: "maximum above UInt32.max clamps to UInt32.max",
                minimum: 64.0,
                maximum: Double(UInt32.max) + 500.0,
                expected: 64...UInt32.max
            ),
        ]
    )
    func coreAudioHALNormalizesBufferFrameSizeRanges(testCase: BufferRangeNormalizationCase) {
        // When
        let actual = CoreAudioHAL.normalizedBufferFrameSizeRange(
            from: AudioValueRange(mMinimum: testCase.minimum, mMaximum: testCase.maximum)
        )

        // Then
        #expect(actual == testCase.expected)
    }

    struct BufferFrameSizeClampCase: Sendable, CustomTestStringConvertible {
        let label: String
        let requested: UInt32
        let range: ClosedRange<UInt32>?
        let expected: UInt32

        var testDescription: String { label }
    }

    @Test(
        "CoreAudioHAL clamps requested buffer frame sizes against hardware ranges safely",
        arguments: [
            BufferFrameSizeClampCase(
                label: "64 within 128...256 -> 128", requested: 64, range: 128...256, expected: 128),
            BufferFrameSizeClampCase(
                label: "128 within 128...256 -> 128", requested: 128, range: 128...256, expected: 128),
            BufferFrameSizeClampCase(
                label: "256 within 128...256 -> 256", requested: 256, range: 128...256, expected: 256),
            BufferFrameSizeClampCase(
                label: "512 within 128...256 -> 256", requested: 512, range: 128...256, expected: 256),
            BufferFrameSizeClampCase(label: "0 with nil range -> 1", requested: 0, range: nil, expected: 1),
            BufferFrameSizeClampCase(label: "128 with nil range -> 128", requested: 128, range: nil, expected: 128),
        ]
    )
    func coreAudioHALClampsBufferFrameSizes(testCase: BufferFrameSizeClampCase) {
        // When
        let actual = CoreAudioHAL.clampedBufferFrameSize(testCase.requested, within: testCase.range)

        // Then
        #expect(actual == testCase.expected)
    }

    @Test("CoreAudioHAL buffer frame size helpers fail gracefully for unknown devices")
    func coreAudioHALBufferFrameSizeUnknownDeviceSafety() {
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

    @Test("AudioLatencyMetrics enum accessors, fallback calculators, and atomic negative-delta guard")
    func latencyMetricsAccessorsAndFallbackPaths() {
        let liveMetrics = AudioLatencyCalculator.liveCaptureMetrics(
            fftSize: 2048,
            sampleRate: 0,  // force fallback to halInfo.sampleRate
            halInfo: CoreAudioDeviceLatencyInfo(
                sampleRate: 48_000.0,
                bufferFrameSize: 256,
                outputDeviceLatency: 48,
                outputSafetyOffset: 32,
                outputStreamLatency: 16
            ),
            measuredSnapshot: nil
        )
        let wrappedLive = AudioLatencyMetrics.liveCapture(liveMetrics)
        #expect(abs(wrappedLive.dspLatencySeconds - (2048.0 / 48_000.0)) < 1e-9)
        #expect(wrappedLive.sampleRate == 48_000.0)

        let fileFallback = AudioLatencyCalculator.filePlaybackMetrics(
            fftSize: 1024,
            sampleRate: 44_100.0,
            dspLatencySeconds: 0,
            timePitchLatencySeconds: 0.01,
            isTimePitchBypassed: false,
            outputPresentationLatencySeconds: 0.02
        )
        let wrappedFile = AudioLatencyMetrics.filePlayback(fileFallback)
        #expect(abs(wrappedFile.dspLatencySeconds - (1024.0 / 44_100.0)) < 1e-9)
        #expect(wrappedFile.sampleRate == 44_100.0)

        let fileZero = AudioLatencyCalculator.filePlaybackMetrics(
            fftSize: 0,
            sampleRate: 0,
            dspLatencySeconds: -1,
            timePitchLatencySeconds: 0,
            isTimePitchBypassed: true,
            outputPresentationLatencySeconds: 0
        )
        #expect(fileZero.dspLatencySeconds == 0)

        // Input monitor aggregate bufferFrameSize fallback: aggregate(0) -> output -> input,
        // and fallbackRates selection when preferred & measured rates are invalid.
        let aggFromOutput = AudioLatencyCalculator.inputMonitorMetrics(
            sampleRate: 0,
            aggregateHALInfo: CoreAudioDeviceLatencyInfo(sampleRate: 0, bufferFrameSize: 0),
            inputDeviceHALInfo: CoreAudioDeviceLatencyInfo(sampleRate: 44_100.0, bufferFrameSize: 64),
            outputDeviceHALInfo: CoreAudioDeviceLatencyInfo(sampleRate: 0, bufferFrameSize: 256),
            measuredSnapshot: nil
        )
        #expect(aggFromOutput.ioBufferFrameSize == 256)
        #expect(aggFromOutput.sampleRate == 44_100.0)

        let aggFromInput = AudioLatencyCalculator.inputMonitorMetrics(
            sampleRate: 48_000.0,
            aggregateHALInfo: CoreAudioDeviceLatencyInfo(sampleRate: 48_000.0, bufferFrameSize: 0),
            inputDeviceHALInfo: CoreAudioDeviceLatencyInfo(sampleRate: 48_000.0, bufferFrameSize: 64),
            outputDeviceHALInfo: CoreAudioDeviceLatencyInfo(sampleRate: 48_000.0, bufferFrameSize: 0),
            measuredSnapshot: nil
        )
        #expect(aggFromInput.ioBufferFrameSize == 64)

        // AtomicLatencySnapshotBox rejects negative / non-finite deltaFrames even when valid == true.
        let box = AtomicLatencySnapshotBox()
        box.store(ioDeltaFrames: -10.0, sampleRate: 48_000.0, ioBufferFrames: 128, valid: true)
        #expect(box.tryLoad() == nil)
        box.store(ioDeltaFrames: .nan, sampleRate: 48_000.0, ioBufferFrames: 128, valid: true)
        #expect(box.tryLoad() == nil)
    }

    @Test("CoreAudioHAL setBufferFrameSize fallbacks, stream latency, and device snapshot helpers")
    func coreAudioHALPureLogicAndHelperContracts() throws {
        // setBufferFrameSize: direct scope range, Global->Output->Input fallback, non-Global nil,
        // 0 rejection, write failure, and readback fallback chain (scope -> Global -> target).
        var writtenTarget: UInt32 = 0
        let directResult = try CoreAudioHAL.setBufferFrameSize(
            32,
            scope: kAudioObjectPropertyScopeGlobal,
            readRange: { $0 == kAudioObjectPropertyScopeGlobal ? 64...512 : nil },
            writeFrameSize: { target, _ in
                writtenTarget = target
                return noErr
            },
            readFrameSize: { $0 == kAudioObjectPropertyScopeGlobal ? 64 : nil }
        )
        #expect(writtenTarget == 64)
        #expect(directResult == 64)

        let inputScopeFallbackResult = try CoreAudioHAL.setBufferFrameSize(
            1024,
            scope: kAudioObjectPropertyScopeGlobal,
            readRange: { $0 == kAudioDevicePropertyScopeInput ? 32...256 : nil },
            writeFrameSize: { target, _ in
                writtenTarget = target
                return noErr
            },
            readFrameSize: { _ in nil }
        )
        #expect(writtenTarget == 256)
        #expect(inputScopeFallbackResult == 256)

        let nonGlobalReadback = try CoreAudioHAL.setBufferFrameSize(
            128,
            scope: kAudioDevicePropertyScopeOutput,
            readRange: { _ in nil },
            writeFrameSize: { _, _ in noErr },
            readFrameSize: { $0 == kAudioObjectPropertyScopeGlobal ? 256 : nil }
        )
        #expect(nonGlobalReadback == 256)

        #expect(throws: AudioCaptureError.self) {
            _ = try CoreAudioHAL.setBufferFrameSize(
                0,
                scope: kAudioDevicePropertyScopeInput,
                readRange: { _ in nil },
                writeFrameSize: { _, _ in noErr },
                readFrameSize: { _ in nil }
            )
        }
        #expect(throws: AudioCaptureError.self) {
            _ = try CoreAudioHAL.setBufferFrameSize(
                128,
                scope: kAudioObjectPropertyScopeGlobal,
                readRange: { _ in 64...512 },
                writeFrameSize: { _, _ in OSStatus(kAudioHardwareUnsupportedOperationError) },
                readFrameSize: { _ in nil }
            )
        }

        // maxStreamLatency & buildDeviceLatencyInfo
        let maxLat = CoreAudioHAL.maxStreamLatency(
            streamIDs: [1, 2, 3, 4],
            readLatency: { id in
                switch id {
                case 1: return 12
                case 2: return nil
                case 3: return 64
                default: return 32
                }
            }
        )
        #expect(maxLat == 64)

        let latencyInfo = CoreAudioHAL.buildDeviceLatencyInfo(
            fallbackSampleRate: 48_000,
            nominalSampleRate: nil,
            globalBufferFrameSize: nil,
            outputBufferFrameSize: 128,
            inputDeviceLatency: 20,
            inputSafetyOffset: nil,
            inputStreamLatency: 8,
            outputDeviceLatency: nil,
            outputSafetyOffset: 16,
            outputStreamLatency: 32
        )
        #expect(latencyInfo.sampleRate == 48_000)
        #expect(latencyInfo.bufferFrameSize == 128)
        #expect(latencyInfo.inputDeviceLatency == 20)
        #expect(latencyInfo.inputSafetyOffset == 0)
        #expect(latencyInfo.outputSafetyOffset == 16)
        #expect(latencyInfo.outputStreamLatency == 32)

        // buildInputDevice
        #expect(throws: AudioCaptureError.self) {
            _ = try CoreAudioHAL.buildInputDevice(
                id: 10,
                isDefault: false,
                inputChannels: 0,
                uidProvider: { "uid" },
                name: "Output Only",
                sampleRate: 48_000,
                transportType: kAudioDeviceTransportTypeUSB
            )
        }
        let builtDevice = try CoreAudioHAL.buildInputDevice(
            id: 11,
            isDefault: true,
            inputChannels: 2,
            uidProvider: { "usb-2i2" },
            name: "USB 2i2",
            sampleRate: nil,
            transportType: kAudioDeviceTransportTypeUSB
        )
        #expect(builtDevice.id == 11)
        #expect(builtDevice.isDefault)
        #expect(builtDevice.sampleRate == 0)
        #expect(builtDevice.transportType == .usb)
    }
}
