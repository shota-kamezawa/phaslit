import CoreAudio
import Foundation
import PhaslitDSP
import Testing

@testable import PhaslitAudio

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
}
