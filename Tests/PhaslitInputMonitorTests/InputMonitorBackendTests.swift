import CPhaslitAtomics
import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import Testing

@testable import PhaslitInputMonitor

@Suite("InputMonitorBackend and IOProc Tests")
struct InputMonitorBackendTests {
    @Test("InputMonitorError provides Japanese descriptions, recovery suggestions, and AudioCaptureError wrapping")
    func errorClassificationAndWrapping() {
        #expect(InputMonitorError.microphonePermissionDenied(status: .denied).isPermissionError)
        #expect(InputMonitorError.microphonePermissionDenied(status: .notDetermined).isPermissionError)
        #expect(InputMonitorError.microphonePermissionDenied(status: .restricted).isPermissionError)
        #expect(!InputMonitorError.noDefaultInputDevice.isPermissionError)

        #expect(!InputMonitorError.microphonePermissionDenied(status: .denied).isRetryableOnReconfiguration)
        #expect(!InputMonitorError.noDefaultInputDevice.isRetryableOnReconfiguration)
        #expect(!InputMonitorError.inputDeviceUnavailable(name: "USB Mic").isRetryableOnReconfiguration)
        #expect(InputMonitorError.noDefaultOutputDevice.isRetryableOnReconfiguration)
        #expect(InputMonitorError.outputDeviceUnavailable(name: "Headphones").isRetryableOnReconfiguration)
        #expect(InputMonitorError.aggregateDeviceCreationFailed(status: -1).isRetryableOnReconfiguration)
        #expect(InputMonitorError.ioStartFailed(status: -1).isRetryableOnReconfiguration)

        // Wrap preserves existing InputMonitorError and translates AudioCaptureError cases.
        #expect(InputMonitorError.wrap(InputMonitorError.noDefaultInputDevice) == .noDefaultInputDevice)
        #expect(
            InputMonitorError.wrap(AudioCaptureError.permissionDenied(status: nil))
                == .microphonePermissionDenied(status: .denied)
        )
        #expect(InputMonitorError.wrap(AudioCaptureError.noDefaultInputDevice) == .noDefaultInputDevice)
        #expect(InputMonitorError.wrap(AudioCaptureError.noDefaultOutputDevice) == .noDefaultOutputDevice)
        #expect(
            InputMonitorError.wrap(AudioCaptureError.outputDeviceUnavailable(name: "DAC"))
                == .outputDeviceUnavailable(name: "DAC")
        )
        #expect(
            InputMonitorError.wrap(AudioCaptureError.devicePropertyUnavailable(property: "buf", status: -1))
                == .devicePropertyUnavailable(property: "buf", status: -1)
        )
        #expect(
            InputMonitorError.wrap(AudioCaptureError.aggregateDeviceCreationFailed(status: -2))
                == .aggregateDeviceCreationFailed(status: -2)
        )
        #expect(
            InputMonitorError.wrap(AudioCaptureError.unsupportedAudioFormat(description: "int16"))
                == .unsupportedAudioFormat(description: "int16")
        )
        #expect(
            InputMonitorError.wrap(AudioCaptureError.ioProcCreationFailed(status: -3))
                == .ioProcCreationFailed(status: -3)
        )
        #expect(
            InputMonitorError.wrap(AudioCaptureError.ioStartFailed(status: -4))
                == .ioStartFailed(status: -4)
        )

        if case .unexpected = InputMonitorError.wrap(AudioCaptureError.selfProcessNotFound) {
            #expect(true)
        } else {
            Issue.record("Expected Process Tap-only AudioCaptureError to wrap into .unexpected")
        }

        if case .unexpected = InputMonitorError.wrap(NSError(domain: "test", code: 9)) {
            #expect(true)
        } else {
            Issue.record("Expected generic NSError to wrap into .unexpected")
        }

        let allErrors: [InputMonitorError] = [
            .microphonePermissionDenied(status: .notDetermined),
            .microphonePermissionDenied(status: .denied),
            .microphonePermissionDenied(status: .restricted),
            .noDefaultInputDevice,
            .noDefaultOutputDevice,
            .inputDeviceUnavailable(name: "Scarlett 2i2"),
            .outputDeviceUnavailable(name: "Speakers"),
            .devicePropertyUnavailable(property: "kAudioDevicePropertyBufferFrameSize", status: -1),
            .aggregateDeviceCreationFailed(status: -1),
            .unsupportedAudioFormat(description: "int16"),
            .ioProcCreationFailed(status: -1),
            .ioStartFailed(status: -1),
            .unexpected(description: "boom"),
        ]
        for error in allErrors {
            #expect(error.errorDescription?.isEmpty == false)
            #expect(error.recoverySuggestion?.isEmpty == false)
        }
    }

    @Test("Real-time inputMonitorIOProc routes audio, reflects lock-free controls, and publishes level & latency")
    func realtimeIOProcEndToEndPassthroughAndTelemetry() throws {
        let sampleRate = 48_000.0
        let frameCount = 128

        let controlStore = InputMonitorControlStore(
            initial: InputMonitorParameters(
                gain: 1.0,
                channelRouting: .ch1Mono,
                isMuted: false
            )
        )
        let levelBox = InputMonitorLevelBox()
        let latencyBox = AtomicLatencySnapshotBox()

        let layout = InputMonitorLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelCount: 2,
            outputBufferOffset: 0,
            outputBufferCount: 1,
            outputIsNonInterleaved: false,
            outputChannelCount: 2
        )

        let context = UnsafeMutablePointer<InputMonitorRenderContext>.allocate(capacity: 1)
        context.initialize(
            to: InputMonitorRenderContext(
                layout: layout,
                sampleRate: sampleRate,
                controlPointer: UnsafePointer(controlStore.pointer),
                levelPointer: levelBox.pointer,
                latencyPointer: latencyBox.pointer,
                cachedParameters: controlStore.load(),
                gainSmoother: InputMonitorGainSmoother(initialGain: 1.0, sampleRate: sampleRate)
            )
        )
        defer {
            context.deinitialize(count: 1)
            context.deallocate()
        }

        // Nil client data is a safe no-op.
        var dummyTime = AudioTimeStamp()
        var dummyInput = AudioBufferList()
        var dummyOutput = AudioBufferList()
        let nilStatus = inputMonitorIOProc(
            AudioObjectID(kAudioObjectUnknown),
            &dummyTime,
            &dummyInput,
            &dummyTime,
            &dummyOutput,
            &dummyTime,
            nil
        )
        #expect(nilStatus == noErr)

        // Prepare synthetic stereo interleaved input: Ch 1 = 0.5, Ch 2 = -0.25.
        var inputSamples = [Float](repeating: 0, count: frameCount * 2)
        for frame in 0..<frameCount {
            inputSamples[frame * 2] = 0.5
            inputSamples[frame * 2 + 1] = -0.25
        }
        var outputSamples = [Float](repeating: 0, count: frameCount * 2)

        func invokeIOProc(inSampleTime: Double?, outSampleTime: Double?) -> OSStatus {
            var nowTime = AudioTimeStamp()
            var inputTime = AudioTimeStamp()
            if let inSampleTime {
                inputTime.mSampleTime = inSampleTime
                inputTime.mFlags = .sampleTimeValid
            }
            var outputTime = AudioTimeStamp()
            if let outSampleTime {
                outputTime.mSampleTime = outSampleTime
                outputTime.mFlags = .sampleTimeValid
            }

            return inputSamples.withUnsafeMutableBytes { inRaw in
                outputSamples.withUnsafeMutableBytes { outRaw in
                    var inList = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(
                            mNumberChannels: 2,
                            mDataByteSize: UInt32(inRaw.count),
                            mData: inRaw.baseAddress
                        )
                    )
                    var outList = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(
                            mNumberChannels: 2,
                            mDataByteSize: UInt32(outRaw.count),
                            mData: outRaw.baseAddress
                        )
                    )
                    return inputMonitorIOProc(
                        AudioObjectID(kAudioObjectUnknown),
                        &nowTime,
                        &inList,
                        &inputTime,
                        &outList,
                        &outputTime,
                        context
                    )
                }
            }
        }

        // Pass 1: Ch 1 Mono -> both ears receive 0.5, level reflects Ch 1 peak/RMS, latency published.
        #expect(invokeIOProc(inSampleTime: 1_000.0, outSampleTime: 1_288.0) == noErr)
        #expect(abs(outputSamples[0] - 0.5) < 1e-5)
        #expect(abs(outputSamples[1] - 0.5) < 1e-5)

        let level1 = try #require(levelBox.tryLoad())
        #expect(abs(level1.leftPeak - 0.5) < 1e-5)
        #expect(abs(level1.rightPeak - 0.5) < 1e-5)
        #expect(level1.frameCount == frameCount)
        #expect(!level1.isClipping)

        let latency1 = try #require(latencyBox.tryLoad())
        #expect(latency1.ioDeltaFrames == 288.0)
        #expect(latency1.sampleRate == sampleRate)
        #expect(latency1.ioBufferFrames == UInt32(frameCount))

        // Pass 2: Switch lock-free to Stereo (Ch 1-2) with gain 0.5 and invalid timestamps
        // (previous valid latency snapshot must remain intact).
        controlStore.store(
            InputMonitorParameters(
                gain: 0.5,
                channelRouting: .ch1And2Stereo,
                isMuted: false
            )
        )
        // Run several callbacks so the 1-pole smoother converges near 0.5.
        for _ in 0..<20 {
            #expect(invokeIOProc(inSampleTime: nil, outSampleTime: nil) == noErr)
        }
        let lastFrameBase = (frameCount - 1) * 2
        #expect(abs(outputSamples[lastFrameBase] - 0.25) < 1e-3)
        #expect(abs(outputSamples[lastFrameBase + 1] - (-0.125)) < 1e-3)

        let level2 = try #require(levelBox.tryLoad())
        // Pre-gain level metering still reflects unattenuated 0.5 (L) and 0.25 (R).
        #expect(abs(level2.leftPeak - 0.5) < 1e-5)
        #expect(abs(level2.rightPeak - 0.25) < 1e-5)
        // Previous latency measurement preserved when timestamps were invalid.
        #expect(latencyBox.tryLoad()?.ioDeltaFrames == 288.0)

        // Pass 3: Mute -> output ramps cleanly to 0.0 while pre-gain input level remains measurable.
        controlStore.update { $0.isMuted = true }
        for _ in 0..<30 {
            #expect(invokeIOProc(inSampleTime: 2_000.0, outSampleTime: 2_256.0) == noErr)
        }
        #expect(abs(outputSamples[lastFrameBase]) < 1e-4)
        #expect(abs(outputSamples[lastFrameBase + 1]) < 1e-4)
        let level3 = try #require(levelBox.tryLoad())
        #expect(abs(level3.leftPeak - 0.5) < 1e-5)
        #expect(latencyBox.tryLoad()?.ioDeltaFrames == 256.0)
    }

    @Test("CoreAudioInputMonitorSession reports fallback/measured latency, live level, and idempotent teardown")
    func coreAudioSessionLatencyLevelAndIdempotentTeardown() throws {
        let inputDevice = AudioInputDevice(
            id: 201,
            uid: "USB-Interface-In",
            name: "USB Interface",
            inputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .usb,
            isDefault: false
        )
        let outputDevice = AudioOutputDevice(
            id: 202,
            uid: "BuiltInSpeakers",
            name: "Built-in Speakers",
            sampleRate: 48_000
        )

        let controlStore = InputMonitorControlStore()
        let levelBox = InputMonitorLevelBox()
        let latencyBox = AtomicLatencySnapshotBox()

        let context = UnsafeMutablePointer<InputMonitorRenderContext>.allocate(capacity: 1)
        context.initialize(
            to: InputMonitorRenderContext(
                layout: InputMonitorLayout(
                    inputBufferOffset: 0,
                    inputBufferCount: 1,
                    inputIsNonInterleaved: false,
                    inputChannelCount: 2,
                    outputBufferCount: 1,
                    outputIsNonInterleaved: false,
                    outputChannelCount: 2
                ),
                sampleRate: 48_000,
                controlPointer: UnsafePointer(controlStore.pointer),
                levelPointer: levelBox.pointer,
                latencyPointer: latencyBox.pointer,
                cachedParameters: controlStore.load(),
                gainSmoother: InputMonitorGainSmoother(initialGain: 0.0, sampleRate: 48_000)
            )
        )

        let topology = InputMonitorHALLatencyTopology.aggregateDevice(
            aggregate: CoreAudioDeviceLatencyInfo(
                sampleRate: 48_000,
                bufferFrameSize: 128,
                inputSafetyOffset: 24,
                outputSafetyOffset: 48
            ),
            inputDevice: CoreAudioDeviceLatencyInfo(
                sampleRate: 48_000,
                inputDeviceLatency: 40,
                inputStreamLatency: 8
            ),
            outputDevice: CoreAudioDeviceLatencyInfo(
                sampleRate: 48_000,
                outputDeviceLatency: 69,
                outputStreamLatency: 425
            )
        )

        let session = CoreAudioInputMonitorSession(
            inputDevice: inputDevice,
            outputDevice: outputDevice,
            requestedBufferSize: .frames128,
            actualBufferFrameSize: 128,
            halTopology: topology,
            controlStore: controlStore,
            levelBox: levelBox,
            latencySnapshotBox: latencyBox,
            ioDeviceID: AudioDeviceID(kAudioObjectUnknown),
            aggregateDeviceID: AudioDeviceID(kAudioObjectUnknown),
            ioProcID: nil,
            renderContext: context
        )

        #expect(session.isAggregateDevice)
        #expect(session.requestedBufferSize == .frames128)
        #expect(session.actualBufferFrameSize == 128)
        #expect(session.levelSnapshot == .silent)

        // Before first IOProc callback: HAL fallback is reported.
        let fallbackMetrics = try #require(session.latencyMetrics)
        #expect(!fallbackMetrics.isMeasured)
        #expect(fallbackMetrics.isAggregateDevice)
        #expect(abs(fallbackMetrics.inputDeviceLatencySeconds - (48.0 / 48_000.0)) < 1e-9)
        #expect(abs(fallbackMetrics.audioIOBufferLatencySeconds - (328.0 / 48_000.0)) < 1e-9)
        #expect(abs(fallbackMetrics.outputDeviceLatencySeconds - (494.0 / 48_000.0)) < 1e-9)

        // Simulate IOProc publishing live level and timestamp delta.
        let activeLevel = InputMonitorLevelSnapshot(
            leftPeak: 0.7,
            rightPeak: 0.3,
            leftRMS: 0.4,
            rightRMS: 0.2,
            isClipping: false,
            frameCount: 128
        )
        levelBox.store(activeLevel)
        latencyBox.store(ioDeltaFrames: 300.0, sampleRate: 48_000.0, ioBufferFrames: 128, valid: true)

        #expect(session.levelSnapshot == activeLevel)
        let measuredMetrics = try #require(session.latencyMetrics)
        #expect(measuredMetrics.isMeasured)
        #expect(abs(measuredMetrics.audioIOBufferLatencySeconds - (300.0 / 48_000.0)) < 1e-9)

        // Teardown resets telemetry, releases context once, and is safely idempotent.
        session.teardown()
        #expect(session.levelSnapshot == .silent)
        #expect(session.latencyMetrics == nil)
        session.teardown()
        #expect(session.levelSnapshot == .silent)
        #expect(session.latencyMetrics == nil)
    }

    @Test("CoreAudioInputMonitorBackend sample rate fallback and unavailable device error handling")
    func backendHelpersAndUnavailableDeviceHandling() {
        #expect(
            CoreAudioInputMonitorBackend.resolveSampleRate(
                outputFormatRate: 48_000,
                inputFormatRate: 44_100,
                deviceNominalRate: 96_000,
                fallbackOutputRate: 44_100
            ) == 48_000
        )
        #expect(
            CoreAudioInputMonitorBackend.resolveSampleRate(
                outputFormatRate: 0,
                inputFormatRate: 44_100,
                deviceNominalRate: 96_000,
                fallbackOutputRate: 48_000
            ) == 96_000
        )
        #expect(
            CoreAudioInputMonitorBackend.resolveSampleRate(
                outputFormatRate: .nan,
                inputFormatRate: 44_100,
                deviceNominalRate: nil,
                fallbackOutputRate: 48_000
            ) == 44_100
        )
        #expect(
            CoreAudioInputMonitorBackend.resolveSampleRate(
                outputFormatRate: 0,
                inputFormatRate: -1,
                deviceNominalRate: .infinity,
                fallbackOutputRate: 0
            ) == 0
        )

        let backend = CoreAudioInputMonitorBackend()
        let deadDevice = AudioInputDevice(
            id: AudioDeviceID(kAudioObjectUnknown),
            uid: "non-existent-device",
            name: "Disconnected Guitar Interface",
            inputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .usb
        )
        let controlStore = InputMonitorControlStore()

        #expect(throws: InputMonitorError.inputDeviceUnavailable(name: "Disconnected Guitar Interface")) {
            _ = try backend.startSession(
                inputDevice: deadDevice,
                bufferSize: .frames128,
                controlStore: controlStore
            )
        }
    }
}
