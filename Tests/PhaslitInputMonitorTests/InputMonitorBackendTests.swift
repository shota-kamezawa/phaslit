import CPhaslitAtomics
import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitLocalization
import Testing

@testable import PhaslitInputMonitor

@Suite("InputMonitorBackend and IOProc Tests")
struct InputMonitorBackendTests {
    @Test("InputMonitorError provides localized descriptions, recovery suggestions, and AudioCaptureError wrapping")
    func errorClassificationAndWrapping() throws {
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

        if case .unexpected(let description) = InputMonitorError.wrap(AudioCaptureError.selfProcessNotFound) {
            #expect(!description.isEmpty)
        } else {
            Issue.record("Expected Process Tap-only AudioCaptureError to wrap into .unexpected")
        }

        if case .unexpected(let description) = InputMonitorError.wrap(NSError(domain: "test", code: 9)) {
            #expect(!description.isEmpty)
        } else {
            Issue.record("Expected generic NSError to wrap into .unexpected")
        }

        let permissionDescriptions = Set(
            [
                InputMonitorError.microphonePermissionDenied(status: .notDetermined).errorDescription,
                InputMonitorError.microphonePermissionDenied(status: .restricted).errorDescription,
                InputMonitorError.microphonePermissionDenied(status: .denied).errorDescription,
            ].compactMap(\.self))
        #expect(permissionDescriptions.count == 3)

        let errorsWithExpectedTokens: [(InputMonitorError, [String])] = [
            (.microphonePermissionDenied(status: .notDetermined), []),
            (.microphonePermissionDenied(status: .denied), []),
            (.microphonePermissionDenied(status: .restricted), []),
            (.noDefaultInputDevice, []),
            (.noDefaultOutputDevice, []),
            (.inputDeviceUnavailable(name: "Scarlett 2i2"), ["Scarlett 2i2"]),
            (.outputDeviceUnavailable(name: "Speakers"), ["Speakers"]),
            (
                .devicePropertyUnavailable(property: "kAudioDevicePropertyBufferFrameSize", status: -1),
                ["kAudioDevicePropertyBufferFrameSize", "-1"]
            ),
            (.aggregateDeviceCreationFailed(status: -1), ["-1"]),
            (.unsupportedAudioFormat(description: "int16"), ["int16"]),
            (.ioProcCreationFailed(status: -1), ["-1"]),
            (.ioStartFailed(status: -1), ["-1"]),
            (.unexpected(description: "boom"), ["boom"]),
        ]
        for language in [PhaslitLanguage.en, .ja] {
            try PhaslitL10n.withLanguage(language) {
                for (error, expectedTokens) in errorsWithExpectedTokens {
                    let description = try #require(error.errorDescription)
                    #expect(!description.isEmpty)
                    #expect(error.recoverySuggestion?.isEmpty == false)
                    for token in expectedTokens {
                        #expect(
                            description.contains(token),
                            "Expected '\(token)' in '\(description)' [\(language.rawValue)]"
                        )
                    }
                }
            }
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
            outputDeviceResolution: AudioOutputDeviceResolution(device: outputDevice),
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

    @Test("Starts single full-duplex device session directly without Aggregate Device and tears down cleanly")
    func singleFullDuplexDeviceSessionLifecycle() throws {
        let state = MockInputMonitorHALState()
        let sharedDevice = AudioInputDevice(
            id: 101,
            uid: "Scarlett-2i2",
            name: "Scarlett 2i2",
            inputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .usb
        )
        state.defaultOutput = AudioOutputDevice(
            id: 101,
            uid: "Scarlett-2i2",
            name: "Scarlett 2i2",
            sampleRate: 48_000,
            transportType: .usb
        )
        state.aliveIDs = [101]
        state.inputChannels[101] = [2]
        state.outputChannels[101] = [2]
        state.inputStreamIDs[101] = [501]
        state.outputStreamIDs[101] = [502]
        state.streamFormats[501] = MockInputMonitorHALState.makeASBD(rate: 48_000, channels: 2)
        state.streamFormats[502] = MockInputMonitorHALState.makeASBD(rate: 48_000, channels: 2)
        state.settableBufferDevices = [101]
        state.setBufferReturn = 64

        let backend = CoreAudioInputMonitorBackend(hal: state.hal)
        let session = try backend.startSession(
            inputDevice: sharedDevice,
            bufferSize: .frames64,
            controlStore: InputMonitorControlStore()
        )

        #expect(!session.isAggregateDevice)
        #expect(session.actualBufferFrameSize == 64)
        #expect(session.inputDevice.id == 101)
        #expect(session.outputDevice.id == 101)
        #expect(state.events == ["createIOProc:101", "startDevice:101"])

        let metrics = try #require(session.latencyMetrics)
        #expect(!metrics.isAggregateDevice)
        #expect(!metrics.isMeasured)

        session.teardown()
        session.teardown()
        #expect(
            state.events == [
                "createIOProc:101",
                "startDevice:101",
                "stopDevice:101",
                "destroyIOProc:101",
            ]
        )
    }

    @Test("Starts Private Aggregate Device for distinct devices, resolves multi-stage formats, and tears down in order")
    func crossDeviceAggregateSessionAndFormatFallbacks() throws {
        let state = MockInputMonitorHALState()
        let inputDevice = AudioInputDevice(
            id: 201,
            uid: "USB-Guitar-In",
            name: "USB Guitar",
            inputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .usb
        )
        state.defaultOutput = AudioOutputDevice(
            id: 202,
            uid: "BuiltInSpeakers",
            name: "Built-in Speakers",
            sampleRate: 48_000,
            transportType: .builtIn
        )
        state.aliveIDs = [201, 202, 300]
        state.inputChannels[201] = [2]
        state.inputChannels[202] = [1]  // leading mic buffer on output device
        state.inputChannels[300] = [1, 2]
        state.outputChannels[202] = [2]
        state.outputChannels[300] = [2]
        state.inputStreamIDs[202] = [600]  // leadingInputStreamCount = 1
        state.inputStreamIDs[300] = [600, 601]
        state.streamFormats[601] = MockInputMonitorHALState.makeASBD(rate: 48_000, channels: 2)
        // Output format falls back: aggregate streams empty -> aggregate deviceStreamFormat missing -> base output.
        state.outputStreamIDs[300] = []
        state.deviceOutputFormats[202] = MockInputMonitorHALState.makeASBD(rate: 48_000, channels: 2)

        // Absorb UnsupportedOperationError when setting buffer size and fall back to read value.
        state.settableBufferDevices = [300]
        state.setBufferError = AudioCaptureError.devicePropertyUnavailable(
            property: "bufferFrameSize",
            status: OSStatus(kAudioHardwareUnsupportedOperationError)
        )
        state.readBufferFrameSize[300] = 256

        let backend = CoreAudioInputMonitorBackend(hal: state.hal)
        let session = try backend.startSession(
            inputDevice: inputDevice,
            bufferSize: .frames128,
            controlStore: InputMonitorControlStore()
        )

        #expect(session.isAggregateDevice)
        #expect(session.actualBufferFrameSize == 256)
        #expect(
            state.events == [
                "createAggregate",
                "createIOProc:300",
                "startDevice:300",
            ]
        )

        session.teardown()
        #expect(
            state.events == [
                "createAggregate",
                "createIOProc:300",
                "startDevice:300",
                "stopDevice:300",
                "destroyIOProc:300",
                "destroyAggregate:300",
            ]
        )
    }

    @Test("Exercises input/output format fallbacks and buffer size non-settable / error paths")
    func formatAndBufferSizeFallbacks() throws {
        // 1. Non-settable buffer size -> falls back to requested rawValue when read returns nil.
        //    Input format falls back to lastStream -> ioDevice deviceStreamFormat -> fallbackInputDevice.
        //    Output format falls back to ioDevice deviceStreamFormat.
        let state = MockInputMonitorHALState()
        let inputDevice = AudioInputDevice(
            id: 201,
            uid: "InUID",
            name: "Input",
            inputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .usb
        )
        state.defaultOutput = AudioOutputDevice(
            id: 202,
            uid: "OutUID",
            name: "Output",
            sampleRate: 48_000
        )
        state.aliveIDs = [201, 202, 300]
        state.inputChannels[201] = [2]
        state.inputChannels[300] = [2]
        state.outputChannels[202] = [2]
        state.outputChannels[300] = [2]
        state.inputStreamIDs[300] = []
        state.deviceInputFormats[201] = MockInputMonitorHALState.makeASBD(rate: 48_000, channels: 2)
        state.outputStreamIDs[300] = []
        state.deviceOutputFormats[300] = MockInputMonitorHALState.makeASBD(rate: 48_000, channels: 2)

        let backend = CoreAudioInputMonitorBackend(hal: state.hal)
        let session = try backend.startSession(
            inputDevice: inputDevice,
            bufferSize: .frames128,
            controlStore: InputMonitorControlStore()
        )
        #expect(session.actualBufferFrameSize == 128)
        session.teardown()

        // 2. Input format falls back to lastStream when leadingInputStreamCount exceeds stream count,
        //    and also tests ioDevice deviceStreamFormat.
        let stateLastStream = MockInputMonitorHALState()
        stateLastStream.defaultOutput = state.defaultOutput
        stateLastStream.aliveIDs = [201, 202, 300]
        stateLastStream.inputChannels[201] = [2]
        stateLastStream.inputChannels[300] = [2]
        stateLastStream.outputChannels[202] = [2]
        stateLastStream.outputChannels[300] = [2]
        stateLastStream.inputStreamIDs[202] = [701, 702]  // leading = 2
        stateLastStream.inputStreamIDs[300] = [703]  // count = 1 < leading -> uses streams.last
        stateLastStream.streamFormats[703] = MockInputMonitorHALState.makeASBD(rate: 48_000, channels: 2)
        stateLastStream.outputStreamIDs[300] = [704]
        stateLastStream.streamFormats[704] = MockInputMonitorHALState.makeASBD(rate: 48_000, channels: 2)

        let sessionLast = try CoreAudioInputMonitorBackend(hal: stateLastStream.hal).startSession(
            inputDevice: inputDevice,
            bufferSize: .frames64,
            controlStore: InputMonitorControlStore()
        )
        sessionLast.teardown()

        // 3. Input format via ioDevice deviceStreamFormat + UnknownProperty buffer error absorption.
        let stateDeviceFormat = MockInputMonitorHALState()
        stateDeviceFormat.defaultOutput = state.defaultOutput
        stateDeviceFormat.aliveIDs = [201, 202, 300]
        stateDeviceFormat.inputChannels[201] = [2]
        stateDeviceFormat.inputChannels[300] = [2]
        stateDeviceFormat.outputChannels[202] = [2]
        stateDeviceFormat.outputChannels[300] = [2]
        stateDeviceFormat.deviceInputFormats[300] = MockInputMonitorHALState.makeASBD(rate: 48_000, channels: 2)
        stateDeviceFormat.deviceOutputFormats[300] = MockInputMonitorHALState.makeASBD(rate: 48_000, channels: 2)
        stateDeviceFormat.settableBufferDevices = [300]
        stateDeviceFormat.setBufferError = AudioCaptureError.devicePropertyUnavailable(
            property: "bufferFrameSize",
            status: OSStatus(kAudioHardwareUnknownPropertyError)
        )
        let sessionDevFmt = try CoreAudioInputMonitorBackend(hal: stateDeviceFormat.hal).startSession(
            inputDevice: inputDevice,
            bufferSize: .frames256,
            controlStore: InputMonitorControlStore()
        )
        #expect(sessionDevFmt.actualBufferFrameSize == 256)
        sessionDevFmt.teardown()
    }

    @Test("Validates device preconditions and rolls back aggregate, IOProc, and context on startup failures")
    func validationErrorsAndReverseRollbacks() {
        let inputDevice = AudioInputDevice(
            id: 201,
            uid: "InUID",
            name: "USB Mic",
            inputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .usb
        )
        let outputDevice = AudioOutputDevice(
            id: 202,
            uid: "OutUID",
            name: "Speakers",
            sampleRate: 48_000
        )

        // 1. Default output lookup fails
        do {
            let state = MockInputMonitorHALState()
            state.aliveIDs = [201]
            state.defaultOutputError = AudioCaptureError.noDefaultOutputDevice
            #expect(throws: InputMonitorError.noDefaultOutputDevice) {
                _ = try CoreAudioInputMonitorBackend(hal: state.hal).startSession(
                    inputDevice: inputDevice,
                    bufferSize: .frames128,
                    controlStore: InputMonitorControlStore()
                )
            }
        }

        // 2. Output device dead
        do {
            let state = MockInputMonitorHALState()
            state.defaultOutput = outputDevice
            state.aliveIDs = [201]
            #expect(throws: InputMonitorError.outputDeviceUnavailable(name: "Speakers")) {
                _ = try CoreAudioInputMonitorBackend(hal: state.hal).startSession(
                    inputDevice: inputDevice,
                    bufferSize: .frames128,
                    controlStore: InputMonitorControlStore()
                )
            }
        }

        // 3. Input 0 channels / Output 0 channels
        do {
            let state = MockInputMonitorHALState()
            state.defaultOutput = outputDevice
            state.aliveIDs = [201, 202]
            state.inputChannels[201] = []
            #expect(throws: InputMonitorError.inputDeviceUnavailable(name: "USB Mic")) {
                _ = try CoreAudioInputMonitorBackend(hal: state.hal).startSession(
                    inputDevice: inputDevice,
                    bufferSize: .frames128,
                    controlStore: InputMonitorControlStore()
                )
            }

            state.inputChannels[201] = [2]
            state.outputChannels[202] = []
            #expect(throws: InputMonitorError.outputDeviceUnavailable(name: "Speakers")) {
                _ = try CoreAudioInputMonitorBackend(hal: state.hal).startSession(
                    inputDevice: inputDevice,
                    bufferSize: .frames128,
                    controlStore: InputMonitorControlStore()
                )
            }
        }

        // 4. Aggregate creation failure
        do {
            let state = MockInputMonitorHALState()
            state.defaultOutput = outputDevice
            state.aliveIDs = [201, 202]
            state.inputChannels[201] = [2]
            state.outputChannels[202] = [2]
            state.createAggregateResult = (OSStatus(-10851), kAudioObjectUnknown)
            #expect(throws: InputMonitorError.aggregateDeviceCreationFailed(status: OSStatus(-10851))) {
                _ = try CoreAudioInputMonitorBackend(hal: state.hal).startSession(
                    inputDevice: inputDevice,
                    bufferSize: .frames128,
                    controlStore: InputMonitorControlStore()
                )
            }
            #expect(state.events == ["createAggregate"])
        }

        // 5. Unhandled buffer size error -> destroys aggregate
        do {
            let state = MockInputMonitorHALState()
            state.defaultOutput = outputDevice
            state.aliveIDs = [201, 202, 300]
            state.inputChannels[201] = [2]
            state.outputChannels[202] = [2]
            state.settableBufferDevices = [300]
            state.setBufferError = AudioCaptureError.devicePropertyUnavailable(property: "buf", status: -50)
            #expect(throws: InputMonitorError.devicePropertyUnavailable(property: "buf", status: -50)) {
                _ = try CoreAudioInputMonitorBackend(hal: state.hal).startSession(
                    inputDevice: inputDevice,
                    bufferSize: .frames128,
                    controlStore: InputMonitorControlStore()
                )
            }
            #expect(state.events == ["createAggregate", "destroyAggregate:300"])
        }

        // 6. Invalid resolved sample rate (0 Hz) -> destroys aggregate
        do {
            let state = MockInputMonitorHALState()
            state.defaultOutput = AudioOutputDevice(id: 202, uid: "OutUID", name: "Speakers", sampleRate: 0)
            state.aliveIDs = [201, 202, 300]
            state.inputChannels[201] = [2]
            state.outputChannels[202] = [2]
            state.deviceInputFormats[300] = MockInputMonitorHALState.makeASBD(rate: 0, channels: 2)
            state.deviceOutputFormats[300] = MockInputMonitorHALState.makeASBD(rate: 0, channels: 2)
            #expect(throws: InputMonitorError.self) {
                _ = try CoreAudioInputMonitorBackend(hal: state.hal).startSession(
                    inputDevice: inputDevice,
                    bufferSize: .frames128,
                    controlStore: InputMonitorControlStore()
                )
            }
            #expect(state.events == ["createAggregate", "destroyAggregate:300"])
        }

        // 7. IOProc creation failure -> deallocates renderContext + destroys aggregate
        do {
            let state = MockInputMonitorHALState()
            state.defaultOutput = outputDevice
            state.aliveIDs = [201, 202, 300]
            state.inputChannels[201] = [2]
            state.inputChannels[300] = [2]
            state.outputChannels[202] = [2]
            state.outputChannels[300] = [2]
            state.deviceInputFormats[300] = MockInputMonitorHALState.makeASBD(rate: 48_000, channels: 2)
            state.deviceOutputFormats[300] = MockInputMonitorHALState.makeASBD(rate: 48_000, channels: 2)
            state.createIOProcStatus = OSStatus(-50)
            #expect(throws: InputMonitorError.ioProcCreationFailed(status: OSStatus(-50))) {
                _ = try CoreAudioInputMonitorBackend(hal: state.hal).startSession(
                    inputDevice: inputDevice,
                    bufferSize: .frames128,
                    controlStore: InputMonitorControlStore()
                )
            }
            #expect(state.events == ["createAggregate", "createIOProc:300", "destroyAggregate:300"])
        }

        // 8. AudioDeviceStart failure -> destroys IOProc + aggregate + renderContext
        do {
            let state = MockInputMonitorHALState()
            state.defaultOutput = outputDevice
            state.aliveIDs = [201, 202, 300]
            state.inputChannels[201] = [2]
            state.inputChannels[300] = [2]
            state.outputChannels[202] = [2]
            state.outputChannels[300] = [2]
            state.deviceInputFormats[300] = MockInputMonitorHALState.makeASBD(rate: 48_000, channels: 2)
            state.deviceOutputFormats[300] = MockInputMonitorHALState.makeASBD(rate: 48_000, channels: 2)
            state.startDeviceStatus = OSStatus(-10863)
            #expect(throws: InputMonitorError.ioStartFailed(status: OSStatus(-10863))) {
                _ = try CoreAudioInputMonitorBackend(hal: state.hal).startSession(
                    inputDevice: inputDevice,
                    bufferSize: .frames128,
                    controlStore: InputMonitorControlStore()
                )
            }
            #expect(
                state.events == [
                    "createAggregate",
                    "createIOProc:300",
                    "startDevice:300",
                    "destroyIOProc:300",
                    "destroyAggregate:300",
                ]
            )
        }
    }

    @Test("Explicit output device selection switches between single-device direct and Private Aggregate topologies")
    func explicitOutputSelectionTopologyBranching() throws {
        let scarlettInput = AudioInputDevice(
            id: 101,
            uid: "Scarlett-2i2",
            name: "Scarlett 2i2",
            inputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .usb
        )
        let scarlettOutput = AudioOutputDevice(
            id: 101,
            uid: "Scarlett-2i2",
            name: "Scarlett 2i2",
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .usb,
            isDefault: false
        )
        let speakers = AudioOutputDevice(
            id: 202,
            uid: "BuiltInSpeakers",
            name: "Built-in Speakers",
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .builtIn,
            isDefault: true
        )
        let usbDAC = AudioOutputDevice(
            id: 203,
            uid: "USB-DAC-Out",
            name: "USB DAC",
            outputChannelCount: 2,
            sampleRate: 96_000,
            transportType: .usb,
            isDefault: false
        )

        // Case 1: Default output is Speakers, but explicit selection matches input device (Scarlett)
        // -> single full-duplex direct path without Aggregate Device.
        do {
            let state = MockInputMonitorHALState()
            state.availableOutputs = [speakers, scarlettOutput, usbDAC]
            state.defaultOutput = speakers
            state.aliveIDs = [101, 202, 203]
            state.inputChannels[101] = [2]
            state.outputChannels[101] = [2]
            state.inputStreamIDs[101] = [501]
            state.outputStreamIDs[101] = [502]
            state.streamFormats[501] = MockInputMonitorHALState.makeASBD(rate: 48_000, channels: 2)
            state.streamFormats[502] = MockInputMonitorHALState.makeASBD(rate: 48_000, channels: 2)
            state.settableBufferDevices = [101]
            state.setBufferReturn = 64

            let backend = CoreAudioInputMonitorBackend(hal: state.hal)
            let session = try backend.startSession(
                inputDevice: scarlettInput,
                bufferSize: .frames64,
                controlStore: InputMonitorControlStore(),
                outputDeviceSelection: .device(uid: "Scarlett-2i2")
            )

            #expect(!session.isAggregateDevice)
            #expect(session.outputDevice.id == 101)
            #expect(session.outputDevice.uid == "Scarlett-2i2")
            #expect(session.outputDevice.outputChannelCount == 2)
            #expect(!session.outputDeviceResolution.didFallbackToSystemDefault)
            #expect(session.outputDeviceResolution.unavailableDeviceUID == nil)
            #expect(session.actualBufferFrameSize == 64)
            #expect(state.events == ["createIOProc:101", "startDevice:101"])
            let metrics = try #require(session.latencyMetrics)
            #expect(!metrics.isAggregateDevice)
            session.teardown()
        }

        // Case 2: Explicit selection targets a distinct non-default device (USB DAC)
        // -> creates Private Aggregate Device with USB DAC as clock master and applies buffer size.
        do {
            let state = MockInputMonitorHALState()
            state.availableOutputs = [speakers, scarlettOutput, usbDAC]
            state.defaultOutput = speakers
            state.aliveIDs = [101, 202, 203, 300]
            state.inputChannels[101] = [2]
            state.inputChannels[300] = [2]
            state.outputChannels[203] = [2]
            state.outputChannels[300] = [2]
            state.deviceInputFormats[300] = MockInputMonitorHALState.makeASBD(rate: 96_000, channels: 2)
            state.deviceOutputFormats[300] = MockInputMonitorHALState.makeASBD(rate: 96_000, channels: 2)
            state.settableBufferDevices = [300]
            state.setBufferReturn = 256

            let backend = CoreAudioInputMonitorBackend(hal: state.hal)
            let session = try backend.startSession(
                inputDevice: scarlettInput,
                bufferSize: .frames256,
                controlStore: InputMonitorControlStore(),
                outputDeviceSelection: .device(uid: "USB-DAC-Out")
            )

            #expect(session.isAggregateDevice)
            #expect(session.outputDevice.id == 203)
            #expect(session.outputDevice.uid == "USB-DAC-Out")
            #expect(session.outputDevice.sampleRate == 96_000)
            #expect(!session.outputDeviceResolution.didFallbackToSystemDefault)
            #expect(session.outputDeviceResolution.unavailableDeviceUID == nil)
            #expect(session.actualBufferFrameSize == 256)
            #expect(state.events == ["createAggregate", "createIOProc:300", "startDevice:300"])
            let description = try #require(state.lastAggregateDescription)
            #expect(description[kAudioAggregateDeviceMainSubDeviceKey as String] as? String == "USB-DAC-Out")
            #expect(description[kAudioAggregateDeviceClockDeviceKey as String] as? String == "USB-DAC-Out")
            let subDevices = try #require(
                description[kAudioAggregateDeviceSubDeviceListKey as String] as? [[String: Any]]
            )
            let outputSubDevice = try #require(
                subDevices.first(where: { ($0[kAudioSubDeviceUIDKey as String] as? String) == "USB-DAC-Out" })
            )
            let inputSubDevice = try #require(
                subDevices.first(where: { ($0[kAudioSubDeviceUIDKey as String] as? String) == "Scarlett-2i2" })
            )
            #expect(outputSubDevice[kAudioSubDeviceDriftCompensationKey as String] as? Bool == false)
            #expect(inputSubDevice[kAudioSubDeviceDriftCompensationKey as String] as? Bool == true)
            let metrics = try #require(session.latencyMetrics)
            #expect(metrics.isAggregateDevice)
            #expect(metrics.sampleRate == 96_000)
            session.teardown()
        }
    }

    @Test("Falls back to system default output when explicit UID is missing, dead, or whitespace-only")
    func explicitOutputSelectionFallbackToSystemDefault() throws {
        let inputDevice = AudioInputDevice(
            id: 101,
            uid: "Scarlett-2i2",
            name: "Scarlett 2i2",
            inputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .usb
        )
        let speakers = AudioOutputDevice(
            id: 202,
            uid: "BuiltInSpeakers",
            name: "Built-in Speakers",
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .builtIn,
            isDefault: true
        )
        let deadDAC = AudioOutputDevice(
            id: 203,
            uid: "Dead-USB-DAC",
            name: "Dead USB DAC",
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .usb,
            isDefault: false
        )

        func makeReadyState() -> MockInputMonitorHALState {
            let state = MockInputMonitorHALState()
            state.availableOutputs = [speakers, deadDAC]
            state.defaultOutput = speakers
            state.aliveIDs = [101, 202, 300]
            state.inputChannels[101] = [2]
            state.inputChannels[300] = [2]
            state.outputChannels[202] = [2]
            state.outputChannels[300] = [2]
            state.deviceInputFormats[300] = MockInputMonitorHALState.makeASBD(rate: 48_000, channels: 2)
            state.deviceOutputFormats[300] = MockInputMonitorHALState.makeASBD(rate: 48_000, channels: 2)
            return state
        }

        // 1. Missing UID -> falls back to system default with unavailableDeviceUID preserved.
        do {
            let state = makeReadyState()
            let session = try CoreAudioInputMonitorBackend(hal: state.hal).startSession(
                inputDevice: inputDevice,
                bufferSize: .frames128,
                controlStore: InputMonitorControlStore(),
                outputDeviceSelection: .device(uid: "Missing-DAC")
            )
            #expect(session.outputDevice.uid == speakers.uid)
            #expect(session.outputDeviceResolution.didFallbackToSystemDefault)
            #expect(session.outputDeviceResolution.unavailableDeviceUID == "Missing-DAC")
            session.teardown()
        }

        // 2. Listed but dead device -> falls back to system default.
        do {
            let state = makeReadyState()
            let session = try CoreAudioInputMonitorBackend(hal: state.hal).startSession(
                inputDevice: inputDevice,
                bufferSize: .frames128,
                controlStore: InputMonitorControlStore(),
                outputDeviceSelection: .device(uid: "Dead-USB-DAC")
            )
            #expect(session.outputDevice.uid == speakers.uid)
            #expect(session.outputDeviceResolution.didFallbackToSystemDefault)
            #expect(session.outputDeviceResolution.unavailableDeviceUID == "Dead-USB-DAC")
            session.teardown()
        }

        // 3. Whitespace-only UID -> falls back with nil unavailableDeviceUID.
        do {
            let state = makeReadyState()
            let session = try CoreAudioInputMonitorBackend(hal: state.hal).startSession(
                inputDevice: inputDevice,
                bufferSize: .frames128,
                controlStore: InputMonitorControlStore(),
                outputDeviceSelection: .device(uid: "   ")
            )
            #expect(session.outputDevice.uid == speakers.uid)
            #expect(session.outputDeviceResolution.didFallbackToSystemDefault)
            #expect(session.outputDeviceResolution.unavailableDeviceUID == nil)
            session.teardown()
        }

        // 4. Fallback system default is also dead -> throws outputDeviceUnavailable.
        do {
            let state = makeReadyState()
            state.aliveIDs = [101]
            #expect(throws: InputMonitorError.outputDeviceUnavailable(name: "Built-in Speakers")) {
                _ = try CoreAudioInputMonitorBackend(hal: state.hal).startSession(
                    inputDevice: inputDevice,
                    bufferSize: .frames128,
                    controlStore: InputMonitorControlStore(),
                    outputDeviceSelection: .device(uid: "Missing-DAC")
                )
            }
        }

        // 5. outputDevices() error is wrapped and propagated as InputMonitorError.
        do {
            let state = makeReadyState()
            state.outputDevicesError = AudioCaptureError.devicePropertyUnavailable(
                property: "outputDevices",
                status: -50
            )
            #expect(throws: InputMonitorError.self) {
                _ = try CoreAudioInputMonitorBackend(hal: state.hal).startSession(
                    inputDevice: inputDevice,
                    bufferSize: .frames128,
                    controlStore: InputMonitorControlStore(),
                    outputDeviceSelection: .device(uid: "USB-DAC-Out")
                )
            }
        }

        // 6. Failure after Private Aggregate creation for explicit output rolls back in reverse order.
        do {
            let usbDAC = AudioOutputDevice(
                id: 204,
                uid: "USB-DAC-Out",
                name: "USB DAC",
                outputChannelCount: 2,
                sampleRate: 48_000,
                transportType: .usb,
                isDefault: false
            )
            let state = makeReadyState()
            state.availableOutputs = [speakers, usbDAC]
            state.aliveIDs = [101, 202, 204, 300]
            state.outputChannels[204] = [2]
            state.createIOProcStatus = -50
            #expect(throws: InputMonitorError.ioProcCreationFailed(status: -50)) {
                _ = try CoreAudioInputMonitorBackend(hal: state.hal).startSession(
                    inputDevice: inputDevice,
                    bufferSize: .frames128,
                    controlStore: InputMonitorControlStore(),
                    outputDeviceSelection: .device(uid: "USB-DAC-Out")
                )
            }
            #expect(state.events == ["createAggregate", "createIOProc:300", "destroyAggregate:300"])
        }
    }
}

private final class MockInputMonitorHALState: @unchecked Sendable {
    var availableOutputs: [AudioOutputDevice] = []
    var outputDevicesError: Error?
    var aliveIDs: Set<AudioDeviceID> = []
    var defaultOutput = AudioOutputDevice(id: 202, uid: "OutUID", name: "Speakers", sampleRate: 48_000)
    var defaultOutputError: Error?
    var inputChannels: [AudioDeviceID: [Int]] = [:]
    var outputChannels: [AudioDeviceID: [Int]] = [:]
    var inputStreamIDs: [AudioDeviceID: [AudioStreamID]] = [:]
    var outputStreamIDs: [AudioDeviceID: [AudioStreamID]] = [:]
    var nominalRates: [AudioDeviceID: Double] = [:]
    var settableBufferDevices: Set<AudioDeviceID> = []
    var setBufferReturn: UInt32 = 128
    var setBufferError: Error?
    var readBufferFrameSize: [AudioDeviceID: UInt32] = [:]
    var streamFormats: [AudioStreamID: AudioStreamBasicDescription] = [:]
    var deviceInputFormats: [AudioDeviceID: AudioStreamBasicDescription] = [:]
    var deviceOutputFormats: [AudioDeviceID: AudioStreamBasicDescription] = [:]
    var createAggregateResult: (OSStatus, AudioDeviceID) = (noErr, 300)
    var lastAggregateDescription: [String: Any]?
    var createIOProcStatus: OSStatus = noErr
    var startDeviceStatus: OSStatus = noErr
    var events: [String] = []

    static func makeASBD(rate: Double, channels: UInt32) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: rate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4 * channels,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4 * channels,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )
    }

    var hal: CoreAudioInputMonitorHAL {
        CoreAudioInputMonitorHAL(
            outputDevices: {
                if let error = self.outputDevicesError {
                    throw error
                }
                return self.availableOutputs
            },
            isDeviceAlive: { self.aliveIDs.contains($0) },
            defaultOutputDevice: {
                if let error = self.defaultOutputError {
                    throw error
                }
                return self.defaultOutput
            },
            streamConfigurationChannelCounts: { deviceID, scope in
                scope == kAudioDevicePropertyScopeInput
                    ? (self.inputChannels[deviceID] ?? [])
                    : (self.outputChannels[deviceID] ?? [])
            },
            streamIDs: { deviceID, scope in
                scope == kAudioDevicePropertyScopeInput
                    ? (self.inputStreamIDs[deviceID] ?? [])
                    : (self.outputStreamIDs[deviceID] ?? [])
            },
            nominalSampleRate: { self.nominalRates[$0] },
            isBufferFrameSizeSettable: { self.settableBufferDevices.contains($0) },
            setBufferFrameSize: { _, _ in
                if let error = self.setBufferError {
                    throw error
                }
                return self.setBufferReturn
            },
            bufferFrameSize: { self.readBufferFrameSize[$0] },
            streamVirtualFormat: { streamID in
                if let format = self.streamFormats[streamID] {
                    return format
                }
                throw AudioCaptureError.devicePropertyUnavailable(property: "streamVirtualFormat", status: -50)
            },
            deviceStreamFormat: { deviceID, scope in
                let table = scope == kAudioDevicePropertyScopeInput ? self.deviceInputFormats : self.deviceOutputFormats
                if let format = table[deviceID] {
                    return format
                }
                throw AudioCaptureError.devicePropertyUnavailable(property: "deviceStreamFormat", status: -50)
            },
            deviceLatencyInfo: { _, fallbackSampleRate in
                CoreAudioDeviceLatencyInfo(
                    sampleRate: fallbackSampleRate,
                    bufferFrameSize: 128,
                    inputDeviceLatency: 32,
                    inputSafetyOffset: 16,
                    inputStreamLatency: 8,
                    outputDeviceLatency: 48,
                    outputSafetyOffset: 16,
                    outputStreamLatency: 12
                )
            },
            createAggregateDevice: { description in
                self.events.append("createAggregate")
                self.lastAggregateDescription = description as? [String: Any]
                return self.createAggregateResult
            },
            destroyAggregateDevice: { deviceID in
                self.events.append("destroyAggregate:\(deviceID)")
                return noErr
            },
            createIOProcID: { deviceID, ioProc, _ in
                self.events.append("createIOProc:\(deviceID)")
                guard self.createIOProcStatus == noErr else {
                    return (self.createIOProcStatus, nil)
                }
                return (noErr, ioProc)
            },
            destroyIOProcID: { deviceID, _ in
                self.events.append("destroyIOProc:\(deviceID)")
                return noErr
            },
            startDevice: { deviceID, _ in
                self.events.append("startDevice:\(deviceID)")
                return self.startDeviceStatus
            },
            stopDevice: { deviceID, _ in
                self.events.append("stopDevice:\(deviceID)")
                return noErr
            }
        )
    }
}
