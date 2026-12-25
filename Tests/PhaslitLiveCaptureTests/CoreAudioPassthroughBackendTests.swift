import CPhaslitAtomics
import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP
import Testing

@testable import PhaslitLiveCapture

@Suite("CoreAudioPassthroughBackend Tests")
struct CoreAudioPassthroughBackendTests {
    private static func makeFloat32ASBD(
        sampleRate: Double = 48_000,
        channels: UInt32 = 2,
        nonInterleaved: Bool = false
    ) -> AudioStreamBasicDescription {
        let bytesPerFrame: UInt32 = nonInterleaved ? 4 : 4 * channels
        let flags: AudioFormatFlags =
            nonInterleaved
            ? (kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved)
            : (kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked)
        return AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: flags,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )
    }

    @Test("Starts system audio session via PID lookup fallback, runs IOProc, updates DSP, and tears down in order")
    func systemAudioSessionLifecycleAndTeardownOrder() throws {
        let state = MockPassthroughHALState()
        // Force fallback from translatePIDToProcessObject(nil) -> processObjectList scan.
        let selfPID = ProcessInfo.processInfo.processIdentifier
        state.translateSelfProcessID = nil
        state.processObjectIDs = [77, 88]
        state.processPIDs = [77: selfPID + 1, 88: selfPID]
        // Output format resolves via fallback #2 (aggregate deviceStreamFormat) and tap via aggregate input stream.
        state.aggregateOutputStreamIDs = []
        state.aggregateDeviceOutputFormat = Self.makeFloat32ASBD(sampleRate: 48_000, channels: 2)
        state.aggregateInputStreamIDs = [901, 902]
        state.streamVirtualFormats[902] = Self.makeFloat32ASBD(sampleRate: 48_000, channels: 2)
        state.outputDeviceInputChannelCounts = [2]
        state.aggregateInputChannelCounts = [2, 2]

        let paramStore = SpatialParameterStore()
        let spectrumBuffer = SpatialSpectrumBuffer()
        let backend = CoreAudioPassthroughBackend(
            dspConfiguration: DSPConfiguration(fftSize: 512, hopSize: 128),
            parameterStore: paramStore,
            spectrumBuffer: spectrumBuffer,
            hal: state.hal
        )
        backend.updateDSPConfiguration(DSPConfiguration(fftSize: 1024, hopSize: 256))
        #expect(backend.dspConfiguration == DSPConfiguration(fftSize: 1024, hopSize: 256))

        let session = try backend.startSession(for: .systemAudio)
        #expect(session.outputDevice.id == 100)
        #expect(session.outputDevice.sampleRate == 48_000)
        #expect(state.lastTapDescription?.isPrivate == true)
        #expect(state.lastTapDescription?.muteBehavior == .muted)
        #expect(state.events == ["createTap", "createAggregate", "createIOProc", "startDevice"])

        // Invoke captured IOProc directly (including nil clientData guard and valid/invalid timestamps).
        let capturedProc = try #require(state.capturedIOProc)
        let clientData = try #require(state.capturedClientData)

        var now = AudioTimeStamp()
        var inTime = AudioTimeStamp()
        var outTime = AudioTimeStamp()
        var dummyIn = AudioBufferList()
        var dummyOut = AudioBufferList()
        #expect(capturedProc(300, &now, &dummyIn, &inTime, &dummyOut, &outTime, nil) == noErr)

        // Metrics before IOProc measurement use fallback DSP + HAL calculation.
        let initialMetrics = try #require(session.latencyMetrics)
        #expect(!initialMetrics.isMeasured)
        #expect(initialMetrics.pitchShiftLatencySeconds == 0)
        let initialPitchInfo = try #require(session.pitchShiftLatencyInfo)
        #expect(!initialPitchInfo.isActive)

        // Setting semitones while disabled keeps the stage bypassed with zero pitch-shift latency.
        backend.setPitchTranspose(PitchTranspose(semitones: 2))
        let pitchInfoDisabled = try #require(session.pitchShiftLatencyInfo)
        #expect(!pitchInfoDisabled.isActive)

        // Enabling pitch shift activates the stage even at 0 semitones.
        backend.setPitchTranspose(.zero)
        backend.setPitchTransposeEnabled(true)
        let pitchInfoZeroActive = try #require(session.pitchShiftLatencyInfo)
        #expect(pitchInfoZeroActive.isActive)
        #expect(pitchInfoZeroActive.configuredLatencySeconds > 0)

        // Restore +2 semitones while enabled and run IOProc with valid timestamps to record round-trip latency.
        backend.setPitchTranspose(PitchTranspose(semitones: 2))
        let pitchInfoActive = try #require(session.pitchShiftLatencyInfo)
        #expect(pitchInfoActive.isActive)
        #expect(pitchInfoActive.configuredLatencySeconds > 0)

        inTime.mFlags = .sampleTimeValid
        inTime.mSampleTime = 1_000
        outTime.mFlags = .sampleTimeValid
        outTime.mSampleTime = 1_512

        let micBuffer = [Float](repeating: 0.0, count: 512)
        let tapBuffer = [Float](repeating: 0.25, count: 512)
        let outBuffer = [Float](repeating: 0.0, count: 512)
        withMockAudioBufferList(buffers: [(2, micBuffer), (2, tapBuffer)]) { inList in
            withMockMutableAudioBufferList(buffers: [(2, outBuffer)]) { outList, _ in
                let status = capturedProc(300, &now, inList, &inTime, outList, &outTime, clientData)
                #expect(status == noErr)
            }
        }

        let measuredMetrics = try #require(session.latencyMetrics)
        #expect(measuredMetrics.isMeasured)
        #expect(measuredMetrics.pitchShiftLatencySeconds > 0)

        // Invalid timestamp delta (negative) must not corrupt the stored measurement.
        inTime.mSampleTime = 2_000
        outTime.mSampleTime = 1_900
        withMockAudioBufferList(buffers: [(2, micBuffer), (2, tapBuffer)]) { inList in
            withMockMutableAudioBufferList(buffers: [(2, outBuffer)]) { outList, _ in
                _ = capturedProc(300, &now, inList, &inTime, outList, &outTime, clientData)
            }
        }
        let metricsAfterInvalidTimestamp = try #require(session.latencyMetrics)
        #expect(metricsAfterInvalidTimestamp.isMeasured)

        // Live DSP update: invalid rejected, identical is no-op, valid publishes swap & is consumed by IOProc.
        #expect(throws: AudioCaptureError.self) {
            _ = try session.updateDSPConfiguration(DSPConfiguration(fftSize: 1000, hopSize: 250))
        }
        #expect(try session.updateDSPConfiguration(DSPConfiguration(fftSize: 1024, hopSize: 256)) == true)
        #expect(try session.updateDSPConfiguration(DSPConfiguration(fftSize: 2048, hopSize: 512)) == true)

        withMockAudioBufferList(buffers: [(2, micBuffer), (2, tapBuffer)]) { inList in
            withMockMutableAudioBufferList(buffers: [(2, outBuffer)]) { outList, _ in
                _ = capturedProc(300, &now, inList, &inTime, outList, &outTime, clientData)
            }
        }
        let updatedMetrics = try #require(session.latencyMetrics)
        #expect(updatedMetrics.fftSize == 2048)

        // Teardown must execute strictly in reverse order and remain idempotent.
        session.teardown()
        session.teardown()
        #expect(
            state.events == [
                "createTap",
                "createAggregate",
                "createIOProc",
                "startDevice",
                "stopDevice:300",
                "destroyIOProc:300",
                "destroyAggregate:300",
                "destroyTap:200",
            ]
        )

        #expect(session.latencyMetrics == nil)
        #expect(session.pitchShiftLatencyInfo == nil)
        #expect(try session.updateDSPConfiguration(DSPConfiguration(fftSize: 512, hopSize: 128)) == false)
    }

    @Test("Starts process-targeted session with base output format fallback and cleans up on deinit")
    func processSessionFallbackAndDeinitTeardown() throws {
        let state = MockPassthroughHALState()
        let process = AudioProcess(
            id: 555,
            pid: 9999,
            bundleID: "com.example.synth",
            name: "Synth",
            isRunning: true,
            isRunningOutput: true
        )
        state.processPIDs[555] = 9999
        // Force fallback #3 (base output deviceStreamFormat) and fallback tap format.
        state.aggregateOutputStreamIDs = []
        state.aggregateDeviceOutputFormat = nil
        state.baseDeviceOutputFormat = Self.makeFloat32ASBD(sampleRate: 44_100, channels: 2)
        state.aggregateInputStreamIDs = []
        state.tapFormat = Self.makeFloat32ASBD(sampleRate: 44_100, channels: 2)

        let backend = CoreAudioPassthroughBackend(hal: state.hal)
        do {
            let session = try backend.startSession(for: .process(process))
            #expect(session.outputDevice.sampleRate == 44_100)
        }
        // Dropping session triggers deinit -> teardown().
        #expect(
            state.events == [
                "createTap",
                "createAggregate",
                "createIOProc",
                "startDevice",
                "stopDevice:300",
                "destroyIOProc:300",
                "destroyAggregate:300",
                "destroyTap:200",
            ]
        )
    }

    @Test("Classifies pre-tap and tap creation failures without leaking resources")
    func preTapAndTapCreationFailures() {
        // 1. Output device dead
        do {
            let state = MockPassthroughHALState()
            state.outputDeviceAlive = false
            let backend = CoreAudioPassthroughBackend(hal: state.hal)
            #expect(throws: AudioCaptureError.outputDeviceUnavailable(name: "Mock Output")) {
                _ = try backend.startSession(for: .systemAudio)
            }
            #expect(state.events.isEmpty)
        }

        // 2. Self process not found
        do {
            let state = MockPassthroughHALState()
            state.translateSelfProcessID = nil
            state.processObjectIDs = []
            let backend = CoreAudioPassthroughBackend(hal: state.hal)
            #expect(throws: AudioCaptureError.selfProcessNotFound) {
                _ = try backend.startSession(for: .systemAudio)
            }
        }

        // 3. Target process not found
        do {
            let state = MockPassthroughHALState()
            let missing = AudioProcess(
                id: 888, pid: 1234, bundleID: nil, name: "Missing", isRunning: false, isRunningOutput: false
            )
            let backend = CoreAudioPassthroughBackend(hal: state.hal)
            #expect(throws: AudioCaptureError.processNotFound(888)) {
                _ = try backend.startSession(for: .process(missing))
            }
        }

        // 4. Tap creation permission denied
        do {
            let state = MockPassthroughHALState()
            state.createTapResult = (OSStatus(kAudioHardwareIllegalOperationError), kAudioObjectUnknown)
            let backend = CoreAudioPassthroughBackend(hal: state.hal)
            #expect(
                throws: AudioCaptureError.permissionDenied(status: OSStatus(kAudioHardwareIllegalOperationError))
            ) {
                _ = try backend.startSession(for: .systemAudio)
            }
        }

        // 5. Tap creation generic failure
        do {
            let state = MockPassthroughHALState()
            state.createTapResult = (OSStatus(-50), kAudioObjectUnknown)
            let backend = CoreAudioPassthroughBackend(hal: state.hal)
            #expect(throws: AudioCaptureError.tapCreationFailed(status: OSStatus(-50))) {
                _ = try backend.startSession(for: .systemAudio)
            }
        }
    }

    @Test("Rolls back partially acquired HAL and unmanaged resources in reverse order on startup failures")
    func startupFailureRollbacksInReverseOrder() {
        // 1. Aggregate creation failure -> destroys tap only
        do {
            let state = MockPassthroughHALState()
            state.createAggregateResult = (OSStatus(-10851), kAudioObjectUnknown)
            let backend = CoreAudioPassthroughBackend(hal: state.hal)
            #expect(throws: AudioCaptureError.aggregateDeviceCreationFailed(status: OSStatus(-10851))) {
                _ = try backend.startSession(for: .systemAudio)
            }
            #expect(state.events == ["createTap", "createAggregate", "destroyTap:200"])
        }

        // 2. Invalid output sample rate -> destroys aggregate + tap
        do {
            let state = MockPassthroughHALState()
            state.streamVirtualFormats[401] = Self.makeFloat32ASBD(sampleRate: 0, channels: 2)
            let backend = CoreAudioPassthroughBackend(hal: state.hal)
            #expect(throws: AudioCaptureError.self) {
                _ = try backend.startSession(for: .systemAudio)
            }
            #expect(state.events == ["createTap", "createAggregate", "destroyAggregate:300", "destroyTap:200"])
        }

        // 3. Invalid tap sample rate -> destroys aggregate + tap
        do {
            let state = MockPassthroughHALState()
            state.tapFormat = Self.makeFloat32ASBD(sampleRate: 0, channels: 2)
            state.aggregateInputStreamIDs = []
            let backend = CoreAudioPassthroughBackend(hal: state.hal)
            #expect(throws: AudioCaptureError.self) {
                _ = try backend.startSession(for: .systemAudio)
            }
            #expect(state.events == ["createTap", "createAggregate", "destroyAggregate:300", "destroyTap:200"])
        }

        // 4. IOProc creation failure -> releases renderContext + destroys aggregate + tap
        do {
            let state = MockPassthroughHALState()
            state.createIOProcStatus = OSStatus(-50)
            let backend = CoreAudioPassthroughBackend(hal: state.hal)
            #expect(throws: AudioCaptureError.ioProcCreationFailed(status: OSStatus(-50))) {
                _ = try backend.startSession(for: .systemAudio)
            }
            #expect(
                state.events == [
                    "createTap",
                    "createAggregate",
                    "createIOProc",
                    "destroyAggregate:300",
                    "destroyTap:200",
                ]
            )
        }

        // 5. AudioDeviceStart failure -> destroys IOProc + aggregate + tap + renderContext
        do {
            let state = MockPassthroughHALState()
            state.startDeviceStatus = OSStatus(-10863)
            let backend = CoreAudioPassthroughBackend(hal: state.hal)
            #expect(throws: AudioCaptureError.ioStartFailed(status: OSStatus(-10863))) {
                _ = try backend.startSession(for: .systemAudio)
            }
            #expect(
                state.events == [
                    "createTap",
                    "createAggregate",
                    "createIOProc",
                    "startDevice",
                    "destroyIOProc:300",
                    "destroyAggregate:300",
                    "destroyTap:200",
                ]
            )
        }
    }

    @Test("resolveOutputDevice selects explicit alive UID and falls back to system default when missing or dead")
    func resolveOutputDeviceDirect() throws {
        let speakers = AudioOutputDevice(
            id: 100,
            uid: "BuiltInSpeakers",
            name: "MacBook Speakers",
            outputChannelCount: 2,
            sampleRate: 48_000,
            isDefault: true
        )
        let usbDAC = AudioOutputDevice(
            id: 250,
            uid: "USB-DAC-01",
            name: "USB DAC",
            outputChannelCount: 2,
            sampleRate: 48_000,
            isDefault: false
        )

        // 1. System default
        do {
            let state = MockPassthroughHALState()
            state.outputDevice = speakers
            let backend = CoreAudioPassthroughBackend(hal: state.hal)
            let resolved = try backend.resolveOutputDevice(for: .systemDefault)
            #expect(resolved.device == speakers)
            #expect(!resolved.didFallbackToSystemDefault)
            #expect(resolved.unavailableDeviceUID == nil)
        }

        // 2. Explicit UID alive
        do {
            let state = MockPassthroughHALState()
            state.outputDevice = speakers
            state.availableOutputDevices = [speakers, usbDAC]
            let backend = CoreAudioPassthroughBackend(hal: state.hal)
            let resolved = try backend.resolveOutputDevice(for: .device(uid: "USB-DAC-01"))
            #expect(resolved.device == usbDAC)
            #expect(!resolved.didFallbackToSystemDefault)
            #expect(resolved.unavailableDeviceUID == nil)
        }

        // 3. Explicit UID missing -> fallback
        do {
            let state = MockPassthroughHALState()
            state.outputDevice = speakers
            state.availableOutputDevices = [speakers]
            let backend = CoreAudioPassthroughBackend(hal: state.hal)
            let resolved = try backend.resolveOutputDevice(for: .device(uid: "Missing-DAC"))
            #expect(resolved.device == speakers)
            #expect(resolved.didFallbackToSystemDefault)
            #expect(resolved.unavailableDeviceUID == "Missing-DAC")
        }

        // 4. Explicit UID dead -> fallback
        do {
            let state = MockPassthroughHALState()
            state.outputDevice = speakers
            state.availableOutputDevices = [speakers, usbDAC]
            state.deadDeviceIDs = [250]
            let backend = CoreAudioPassthroughBackend(hal: state.hal)
            let resolved = try backend.resolveOutputDevice(for: .device(uid: "USB-DAC-01"))
            #expect(resolved.device == speakers)
            #expect(resolved.didFallbackToSystemDefault)
            #expect(resolved.unavailableDeviceUID == "USB-DAC-01")
        }

        // 5. Whitespace-only UID -> fallback with nil unavailableDeviceUID
        do {
            let state = MockPassthroughHALState()
            state.outputDevice = speakers
            state.availableOutputDevices = [speakers, usbDAC]
            let backend = CoreAudioPassthroughBackend(hal: state.hal)
            let resolved = try backend.resolveOutputDevice(for: .device(uid: "   "))
            #expect(resolved.device == speakers)
            #expect(resolved.didFallbackToSystemDefault)
            #expect(resolved.unavailableDeviceUID == nil)
        }

        // 6. Fallback default dead -> throws outputDeviceUnavailable
        do {
            let state = MockPassthroughHALState()
            state.outputDevice = speakers
            state.availableOutputDevices = []
            state.outputDeviceAlive = false
            let backend = CoreAudioPassthroughBackend(hal: state.hal)
            #expect(throws: AudioCaptureError.outputDeviceUnavailable(name: "MacBook Speakers")) {
                _ = try backend.resolveOutputDevice(for: .device(uid: "Missing-DAC"))
            }
        }
    }

    @Test("Resolves explicit output device UID when alive and falls back to system default when missing or dead")
    func explicitOutputDeviceSelectionAndFallback() throws {
        let speakers = AudioOutputDevice(
            id: 100,
            uid: "BuiltInSpeakers",
            name: "MacBook Speakers",
            outputChannelCount: 2,
            sampleRate: 48_000,
            isDefault: true
        )
        let usbDAC = AudioOutputDevice(
            id: 250,
            uid: "USB-DAC-01",
            name: "USB DAC",
            outputChannelCount: 2,
            sampleRate: 48_000,
            isDefault: false
        )

        // 1. Explicit UID present and alive -> targets USB DAC with no fallback.
        do {
            let state = MockPassthroughHALState()
            state.outputDevice = speakers
            state.availableOutputDevices = [speakers, usbDAC]
            let backend = CoreAudioPassthroughBackend(hal: state.hal)

            let session = try backend.startSession(for: .systemAudio, outputDeviceSelection: .device(uid: "USB-DAC-01"))
            #expect(session.outputDevice.id == 250)
            #expect(session.outputDevice.uid == "USB-DAC-01")
            #expect(!session.outputDeviceResolution.didFallbackToSystemDefault)
            #expect(session.outputDeviceResolution.unavailableDeviceUID == nil)
            let subDevices = state.lastAggregateDescription?[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]]
            #expect(subDevices?.first?[kAudioSubDeviceUIDKey] as? String == "USB-DAC-01")
            session.teardown()
        }

        // 2. Explicit UID missing -> falls back to system default and reports unavailable UID.
        do {
            let state = MockPassthroughHALState()
            state.outputDevice = speakers
            state.availableOutputDevices = [speakers]
            let backend = CoreAudioPassthroughBackend(hal: state.hal)

            let session = try backend.startSession(
                for: .systemAudio,
                outputDeviceSelection: .device(uid: "Missing-DAC")
            )
            #expect(session.outputDevice.id == 100)
            #expect(session.outputDevice.uid == "BuiltInSpeakers")
            #expect(session.outputDeviceResolution.didFallbackToSystemDefault)
            #expect(session.outputDeviceResolution.unavailableDeviceUID == "Missing-DAC")
            session.teardown()
        }

        // 3. Explicit UID present in catalog but not alive -> falls back to system default.
        do {
            let state = MockPassthroughHALState()
            state.outputDevice = speakers
            state.availableOutputDevices = [speakers, usbDAC]
            state.deadDeviceIDs = [250]
            let backend = CoreAudioPassthroughBackend(hal: state.hal)

            let session = try backend.startSession(for: .systemAudio, outputDeviceSelection: .device(uid: "USB-DAC-01"))
            #expect(session.outputDevice.id == 100)
            #expect(session.outputDeviceResolution.didFallbackToSystemDefault)
            #expect(session.outputDeviceResolution.unavailableDeviceUID == "USB-DAC-01")
            session.teardown()
        }

        // 4. Explicit UID missing and fallback default is also not alive -> throws outputDeviceUnavailable.
        do {
            let state = MockPassthroughHALState()
            state.outputDevice = speakers
            state.availableOutputDevices = []
            state.outputDeviceAlive = false
            let backend = CoreAudioPassthroughBackend(hal: state.hal)

            #expect(throws: AudioCaptureError.outputDeviceUnavailable(name: "MacBook Speakers")) {
                _ = try backend.startSession(for: .systemAudio, outputDeviceSelection: .device(uid: "Missing-DAC"))
            }
            #expect(state.events.isEmpty)
        }

        // 5. Explicit UID session start failure rolls back IOProc, aggregate, and tap in reverse order.
        do {
            let state = MockPassthroughHALState()
            state.outputDevice = speakers
            state.availableOutputDevices = [speakers, usbDAC]
            state.startDeviceStatus = OSStatus(-10863)
            let backend = CoreAudioPassthroughBackend(hal: state.hal)

            #expect(throws: AudioCaptureError.ioStartFailed(status: OSStatus(-10863))) {
                _ = try backend.startSession(for: .systemAudio, outputDeviceSelection: .device(uid: "USB-DAC-01"))
            }
            let subDevices = state.lastAggregateDescription?[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]]
            #expect(subDevices?.first?[kAudioSubDeviceUIDKey] as? String == "USB-DAC-01")
            #expect(
                state.events == [
                    "createTap",
                    "createAggregate",
                    "createIOProc",
                    "startDevice",
                    "destroyIOProc:300",
                    "destroyAggregate:300",
                    "destroyTap:200",
                ]
            )
        }
    }

    @Test("beginMutedHandoff silences IOProc output while keeping Process Tap alive until teardown")
    func beginMutedHandoffSilencesOutputAndKeepsTapAlive() throws {
        let state = MockPassthroughHALState()
        let backend = CoreAudioPassthroughBackend(
            dspConfiguration: DSPConfiguration(fftSize: 512, hopSize: 128),
            hal: state.hal
        )
        let session = try #require(try backend.startSession(for: .systemAudio) as? CoreAudioPassthroughSession)
        let capturedProc = try #require(state.capturedIOProc)
        let clientData = try #require(state.capturedClientData)

        var now = AudioTimeStamp()
        var inTime = AudioTimeStamp()
        var outTime = AudioTimeStamp()
        let tapBuffer = [Float](repeating: 0.5, count: 1_024)

        // Warm up past STFT latency + startup fade-in so output is non-zero before handoff.
        var activePeak: Float = 0
        for _ in 0..<4 {
            let outBuffer = [Float](repeating: 0.0, count: 1_024)
            withMockAudioBufferList(buffers: [(2, tapBuffer)]) { inList in
                withMockMutableAudioBufferList(buffers: [(2, outBuffer)]) { outList, readOut in
                    let status = capturedProc(300, &now, inList, &inTime, outList, &outTime, clientData)
                    #expect(status == noErr)
                    let samples = readOut()[0]
                    for sample in samples {
                        activePeak = max(activePeak, abs(sample))
                    }
                }
            }
        }
        #expect(activePeak > 0.1)

        // Enter muted handoff: Process Tap and IOProc must remain alive (no stop/destroy events yet).
        session.beginMutedHandoff()
        #expect(!state.events.contains { $0.hasPrefix("destroyTap") || $0.hasPrefix("stopDevice") })

        // First callback fades out the tail to exact silence.
        withMockAudioBufferList(buffers: [(2, tapBuffer)]) { inList in
            withMockMutableAudioBufferList(buffers: [(2, [Float](repeating: 0.25, count: 1_024))]) { outList, readOut in
                let status = capturedProc(300, &now, inList, &inTime, outList, &outTime, clientData)
                #expect(status == noErr)
                let samples = readOut()[0]
                #expect(samples.suffix(256).allSatisfy { $0 == 0 })
            }
        }

        // Subsequent callbacks write exact zeros while keeping the tap alive.
        withMockAudioBufferList(buffers: [(2, tapBuffer)]) { inList in
            withMockMutableAudioBufferList(buffers: [(2, [Float](repeating: 0.9, count: 1_024))]) { outList, readOut in
                let status = capturedProc(300, &now, inList, &inTime, outList, &outTime, clientData)
                #expect(status == noErr)
                #expect(readOut()[0].allSatisfy { $0 == 0 })
            }
        }
        #expect(!state.events.contains { $0.hasPrefix("destroyTap") || $0.hasPrefix("stopDevice") })

        session.teardown()
        #expect(state.events.contains("stopDevice:300"))
        #expect(state.events.contains("destroyTap:200"))
    }

    @Test("waitUntilMutedHandoffSilent waits for fade-out silence and honors cancellation and timeout")
    func waitUntilMutedHandoffSilentBehavior() throws {
        // 1. Timeout, cancellation, and single-callback completion for buffer >= fade-out length (512 >= 192 frames).
        do {
            let state = MockPassthroughHALState()
            let backend = CoreAudioPassthroughBackend(
                dspConfiguration: DSPConfiguration(fftSize: 512, hopSize: 128),
                hal: state.hal
            )
            let session = try #require(try backend.startSession(for: .systemAudio) as? CoreAudioPassthroughSession)
            defer { session.teardown() }
            let capturedProc = try #require(state.capturedIOProc)
            let clientData = try #require(state.capturedClientData)
            let renderContext = clientData.assumingMemoryBound(to: PassthroughRenderContext.self)

            // Timeout exits promptly when mute has not completed.
            let timeoutStart = Date()
            session.waitUntilMutedHandoffSilent(timeout: 0.02, shouldCancel: { false })
            #expect(Date().timeIntervalSince(timeoutStart) < 0.25)

            // Cancellation exits immediately without waiting for the full timeout.
            let cancelStart = Date()
            session.waitUntilMutedHandoffSilent(timeout: 1.0, shouldCancel: { true })
            #expect(Date().timeIntervalSince(cancelStart) < 0.2)

            // Warm up past STFT latency + startup fade-in so trailing samples are non-zero before arming mute.
            var now = AudioTimeStamp()
            var inTime = AudioTimeStamp()
            var outTime = AudioTimeStamp()
            let tapBuffer = [Float](repeating: 0.5, count: 1_024)
            var lastTrailingSample: Float = 0
            for _ in 0..<4 {
                withMockAudioBufferList(buffers: [(2, tapBuffer)]) { inList in
                    withMockMutableAudioBufferList(buffers: [(2, [Float](repeating: 0.0, count: 1_024))]) {
                        outList, readOut in
                        let status = capturedProc(300, &now, inList, &inTime, outList, &outTime, clientData)
                        #expect(status == noErr)
                        lastTrailingSample = readOut()[0].last ?? 0
                    }
                }
            }
            #expect(abs(lastTrailingSample) > 0.1)

            // Arm muted handoff and run exactly ONE 512-frame callback: fade-out (192 frames) finishes in-callback.
            session.beginMutedHandoff()
            withMockAudioBufferList(buffers: [(2, tapBuffer)]) { inList in
                withMockMutableAudioBufferList(buffers: [(2, [Float](repeating: 0.0, count: 1_024))]) { outList, _ in
                    let status = capturedProc(300, &now, inList, &inTime, outList, &outTime, clientData)
                    #expect(status == noErr)
                }
            }
            #expect(phaslit_atomic_generation_load(renderContext.pointee.handoffMuteSilentFlag) == 1)

            let silentStart = Date()
            session.waitUntilMutedHandoffSilent(timeout: 1.0, shouldCancel: { false })
            #expect(Date().timeIntervalSince(silentStart) < 0.2)
        }

        // 2. Small buffer (< fade-out length, 64 frames at 48 kHz -> 192-frame fade completes on 3rd callback).
        do {
            let state = MockPassthroughHALState()
            let backend = CoreAudioPassthroughBackend(
                dspConfiguration: DSPConfiguration(fftSize: 512, hopSize: 128),
                hal: state.hal
            )
            let session = try #require(try backend.startSession(for: .systemAudio) as? CoreAudioPassthroughSession)
            defer { session.teardown() }
            let capturedProc = try #require(state.capturedIOProc)
            let clientData = try #require(state.capturedClientData)
            let renderContext = clientData.assumingMemoryBound(to: PassthroughRenderContext.self)

            var now = AudioTimeStamp()
            var inTime = AudioTimeStamp()
            var outTime = AudioTimeStamp()
            let warmupBuffer = [Float](repeating: 0.5, count: 1_024)
            var lastTrailingSample: Float = 0
            for _ in 0..<4 {
                withMockAudioBufferList(buffers: [(2, warmupBuffer)]) { inList in
                    withMockMutableAudioBufferList(buffers: [(2, [Float](repeating: 0.0, count: 1_024))]) {
                        outList, readOut in
                        let status = capturedProc(300, &now, inList, &inTime, outList, &outTime, clientData)
                        #expect(status == noErr)
                        lastTrailingSample = readOut()[0].last ?? 0
                    }
                }
            }
            #expect(abs(lastTrailingSample) > 0.1)

            session.beginMutedHandoff()
            let smallTapBuffer = [Float](repeating: 0.5, count: 128)  // 64 stereo frames

            // Callbacks 1 & 2 (64 and 128 frames): fade-out is still in progress, silent flag must stay 0.
            for _ in 0..<2 {
                withMockAudioBufferList(buffers: [(2, smallTapBuffer)]) { inList in
                    withMockMutableAudioBufferList(buffers: [(2, [Float](repeating: 0.0, count: 128))]) { outList, _ in
                        let status = capturedProc(300, &now, inList, &inTime, outList, &outTime, clientData)
                        #expect(status == noErr)
                    }
                }
                #expect(phaslit_atomic_generation_load(renderContext.pointee.handoffMuteSilentFlag) == 0)
            }

            // Callback 3 (192 frames): fade-out finishes and silent flag is signaled immediately without a 4th callback.
            withMockAudioBufferList(buffers: [(2, smallTapBuffer)]) { inList in
                withMockMutableAudioBufferList(buffers: [(2, [Float](repeating: 0.0, count: 128))]) { outList, _ in
                    let status = capturedProc(300, &now, inList, &inTime, outList, &outTime, clientData)
                    #expect(status == noErr)
                }
            }
            #expect(phaslit_atomic_generation_load(renderContext.pointee.handoffMuteSilentFlag) == 1)

            let silentStart = Date()
            session.waitUntilMutedHandoffSilent(timeout: 1.0, shouldCancel: { false })
            #expect(Date().timeIntervalSince(silentStart) < 0.2)

            // Callback 4: subsequent callback writes exact zeros and does not re-increment the silent flag.
            withMockAudioBufferList(buffers: [(2, smallTapBuffer)]) { inList in
                withMockMutableAudioBufferList(buffers: [(2, [Float](repeating: 0.9, count: 128))]) {
                    outList, readOut in
                    let status = capturedProc(300, &now, inList, &inTime, outList, &outTime, clientData)
                    #expect(status == noErr)
                    #expect(readOut()[0].allSatisfy { $0 == 0 })
                }
            }
            #expect(phaslit_atomic_generation_load(renderContext.pointee.handoffMuteSilentFlag) == 1)
        }
    }

    @Test("Reuses detached Process Tap across output device switches and destroys it once on final teardown")
    func reusesDetachedProcessTapAcrossOutputDeviceSwitch() throws {
        let speakers = AudioOutputDevice(
            id: 100,
            uid: "BuiltInSpeakers",
            name: "MacBook Speakers",
            outputChannelCount: 2,
            sampleRate: 48_000,
            isDefault: true
        )
        let headphones = AudioOutputDevice(
            id: 250,
            uid: "Headphones",
            name: "Headphones",
            outputChannelCount: 2,
            sampleRate: 48_000,
            isDefault: false
        )
        let state = MockPassthroughHALState()
        state.outputDevice = speakers
        state.availableOutputDevices = [speakers, headphones]
        state.createAggregateResults = [(noErr, 300), (noErr, 301)]
        let backend = CoreAudioPassthroughBackend(hal: state.hal)

        let firstSession = try backend.startSession(for: .systemAudio, outputDeviceSelection: .systemDefault)
        let detachedTap = try #require(firstSession.teardownAndDetachReusableTap())
        // Subsequent detach on an already torn-down session returns nil and does not repeat teardown.
        #expect(firstSession.teardownAndDetachReusableTap() == nil)
        #expect(
            state.events == [
                "createTap",
                "createAggregate",
                "createIOProc",
                "startDevice",
                "stopDevice:300",
                "destroyIOProc:300",
                "destroyAggregate:300",
            ]
        )

        let secondSession = try backend.startSession(
            for: .systemAudio,
            outputDeviceSelection: .device(uid: headphones.uid),
            reusingTap: detachedTap
        )
        #expect(secondSession.outputDevice.id == headphones.id)
        let subDevices = state.lastAggregateDescription?[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]]
        #expect(subDevices?.first?[kAudioSubDeviceUIDKey] as? String == headphones.uid)
        let tapList = state.lastAggregateDescription?[kAudioAggregateDeviceTapListKey] as? [[String: Any]]
        #expect(tapList?.first?[kAudioSubTapUIDKey] as? String == state.tapUIDValue)
        // Only one createTap occurred across both sessions.
        #expect(state.events.filter { $0 == "createTap" }.count == 1)

        secondSession.teardown()
        #expect(state.events.filter { $0.hasPrefix("destroyTap:") } == ["destroyTap:200"])

        // Invalidating an unused tap destroys it exactly once.
        do {
            let unusedState = MockPassthroughHALState()
            let unusedBackend = CoreAudioPassthroughBackend(hal: unusedState.hal)
            let session = try unusedBackend.startSession(for: .systemAudio)
            let unusedTap = try #require(session.teardownAndDetachReusableTap())
            unusedTap.invalidate()
            unusedTap.invalidate()
            #expect(unusedState.events.filter { $0.hasPrefix("destroyTap:") } == ["destroyTap:200"])
        }
    }

    @Test("Falls back to creating a fresh Process Tap when reusing a tap fails during tapUID or aggregate creation")
    func fallsBackToFreshTapWhenReusedTapFailsAggregateCreation() throws {
        // 1. Reused tap fails createAggregateDevice -> invalidates old tap (200), creates fresh tap (201), succeeds.
        do {
            let state = MockPassthroughHALState()
            state.createTapResults = [(noErr, 200), (noErr, 201)]
            state.createAggregateResults = [
                (noErr, 300),
                (OSStatus(-10851), kAudioObjectUnknown),
                (noErr, 301),
            ]
            let backend = CoreAudioPassthroughBackend(hal: state.hal)

            let firstSession = try backend.startSession(for: .systemAudio)
            let detachedTap = try #require(firstSession.teardownAndDetachReusableTap())

            let secondSession = try backend.startSession(
                for: .systemAudio,
                outputDeviceSelection: .systemDefault,
                reusingTap: detachedTap
            )
            #expect(state.events.filter { $0 == "createTap" }.count == 2)
            #expect(state.events.contains("destroyTap:200"))
            #expect(!state.events.contains("destroyTap:201"))

            secondSession.teardown()
            #expect(state.events.filter { $0.hasPrefix("destroyTap:") } == ["destroyTap:200", "destroyTap:201"])
        }

        // 2. Reused tap fails tapUID lookup -> invalidates old tap (200), creates fresh tap (201), succeeds.
        do {
            let state = MockPassthroughHALState()
            state.createTapResults = [(noErr, 200), (noErr, 201)]
            state.createAggregateResults = [(noErr, 300), (noErr, 301)]
            let backend = CoreAudioPassthroughBackend(hal: state.hal)

            let firstSession = try backend.startSession(for: .systemAudio)
            let detachedTap = try #require(firstSession.teardownAndDetachReusableTap())

            state.queuedTapUIDErrors = [
                AudioCaptureError.devicePropertyUnavailable(property: "tapUID", status: -50)
            ]
            let secondSession = try backend.startSession(
                for: .systemAudio,
                outputDeviceSelection: .systemDefault,
                reusingTap: detachedTap
            )
            #expect(state.events.filter { $0 == "createTap" }.count == 2)
            #expect(state.events.contains("destroyTap:200"))
            secondSession.teardown()
            #expect(state.events.filter { $0.hasPrefix("destroyTap:") } == ["destroyTap:200", "destroyTap:201"])
        }
    }

    @Test("Detached Process Tap survives outputDeviceUnavailable and post-aggregate startDevice rollback")
    func reusedTapSurvivesOutputDeviceUnavailableAndPostAggregateRollback() throws {
        let state = MockPassthroughHALState()
        state.createAggregateResults = [(noErr, 300), (noErr, 301), (noErr, 302)]
        let backend = CoreAudioPassthroughBackend(hal: state.hal)

        let firstSession = try backend.startSession(for: .systemAudio)
        let detachedTap = try #require(firstSession.teardownAndDetachReusableTap())

        // 1. resolveOutputDevice fails -> reused tap is NOT destroyed.
        state.outputDeviceAlive = false
        #expect(throws: AudioCaptureError.outputDeviceUnavailable(name: "Mock Output")) {
            _ = try backend.startSession(
                for: .systemAudio,
                outputDeviceSelection: .systemDefault,
                reusingTap: detachedTap
            )
        }
        #expect(!state.events.contains { $0.hasPrefix("destroyTap:") })

        // 2. Aggregate creation succeeds but startDevice fails -> aggregate/IOProc rolled back, reused tap preserved.
        state.outputDeviceAlive = true
        state.startDeviceStatus = OSStatus(-10863)
        #expect(throws: AudioCaptureError.ioStartFailed(status: OSStatus(-10863))) {
            _ = try backend.startSession(
                for: .systemAudio,
                outputDeviceSelection: .systemDefault,
                reusingTap: detachedTap
            )
        }
        #expect(state.events.contains("destroyIOProc:301"))
        #expect(state.events.contains("destroyAggregate:301"))
        #expect(!state.events.contains { $0.hasPrefix("destroyTap:") })

        // 3. Next retry succeeds reusing the exact same Process Tap without calling createProcessTap again.
        state.startDeviceStatus = noErr
        let recoveredSession = try backend.startSession(
            for: .systemAudio,
            outputDeviceSelection: .systemDefault,
            reusingTap: detachedTap
        )
        #expect(state.events.filter { $0 == "createTap" }.count == 1)

        recoveredSession.teardown()
        #expect(state.events.filter { $0.hasPrefix("destroyTap:") } == ["destroyTap:200"])
    }

    @Test("Destroys the reused tap and the fallback tap exactly once when both aggregate attachments fail")
    func fallbackFreshTapFailureDestroysEachTapOnce() throws {
        let state = MockPassthroughHALState()
        state.createTapResults = [(noErr, 200), (noErr, 201)]
        state.createAggregateResults = [
            (noErr, 300),
            (OSStatus(-10851), kAudioObjectUnknown),
            (OSStatus(-10851), kAudioObjectUnknown),
        ]
        let backend = CoreAudioPassthroughBackend(hal: state.hal)

        let firstSession = try backend.startSession(for: .systemAudio)
        let detachedTap = try #require(firstSession.teardownAndDetachReusableTap())

        #expect(throws: AudioCaptureError.aggregateDeviceCreationFailed(status: OSStatus(-10851))) {
            _ = try backend.startSession(
                for: .systemAudio,
                outputDeviceSelection: .systemDefault,
                reusingTap: detachedTap
            )
        }
        #expect(state.events.filter { $0 == "createTap" }.count == 2)
        #expect(state.events.filter { $0.hasPrefix("destroyTap:") } == ["destroyTap:200", "destroyTap:201"])

        // The caller still holds the reused tap and invalidates it again on the final failure path.
        detachedTap.invalidate()
        #expect(state.events.filter { $0.hasPrefix("destroyTap:") } == ["destroyTap:200", "destroyTap:201"])
    }
}

// MARK: - Test Doubles

private final class MockPassthroughHALState: @unchecked Sendable {
    var outputDevice = AudioOutputDevice(
        id: 100,
        uid: "MockOutputUID",
        name: "Mock Output",
        sampleRate: 48_000
    )
    var availableOutputDevices: [AudioOutputDevice] = []
    var outputDeviceAlive = true
    var deadDeviceIDs: Set<AudioDeviceID> = []
    var outputDeviceInputChannelCounts: [Int] = []
    var aggregateInputChannelCounts: [Int] = [2]
    var translateSelfProcessID: AudioObjectID? = 900
    var processObjectIDs: [AudioObjectID] = [900]
    var processPIDs: [AudioObjectID: pid_t] = [:]

    var createTapResult: (OSStatus, AudioObjectID) = (noErr, 200)
    var createTapResults: [(OSStatus, AudioObjectID)] = []
    var tapUIDValue = "mock-tap-uid"
    var queuedTapUIDErrors: [any Error] = []
    var tapFormat = AudioStreamBasicDescription(
        mSampleRate: 48_000,
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 8,
        mFramesPerPacket: 1,
        mBytesPerFrame: 8,
        mChannelsPerFrame: 2,
        mBitsPerChannel: 32,
        mReserved: 0
    )

    var createAggregateResult: (OSStatus, AudioDeviceID) = (noErr, 300)
    var createAggregateResults: [(OSStatus, AudioDeviceID)] = []
    private var createdAggregateIDs: Set<AudioDeviceID> = []
    var aggregateOutputStreamIDs: [AudioStreamID] = [401]
    var aggregateInputStreamIDs: [AudioStreamID] = [402]
    var streamVirtualFormats: [AudioStreamID: AudioStreamBasicDescription] = [
        401: AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        ),
        402: AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        ),
    ]
    var aggregateDeviceOutputFormat: AudioStreamBasicDescription?
    var baseDeviceOutputFormat: AudioStreamBasicDescription?

    var createIOProcStatus: OSStatus = noErr
    var startDeviceStatus: OSStatus = noErr

    var lastTapDescription: CATapDescription?
    var lastAggregateDescription: [String: Any]?
    var capturedIOProc: AudioDeviceIOProc?
    var capturedClientData: UnsafeMutableRawPointer?
    var events: [String] = []

    var hal: CoreAudioPassthroughHAL {
        CoreAudioPassthroughHAL(
            outputDevices: {
                self.availableOutputDevices.isEmpty ? [self.outputDevice] : self.availableOutputDevices
            },
            defaultOutputDevice: { self.outputDevice },
            isDeviceAlive: { deviceID in
                self.outputDeviceAlive && !self.deadDeviceIDs.contains(deviceID)
            },
            streamConfigurationChannelCounts: { deviceID, scope in
                if !self.createdAggregateIDs.contains(deviceID) && scope == kAudioDevicePropertyScopeInput {
                    return self.outputDeviceInputChannelCounts
                }
                return self.aggregateInputChannelCounts
            },
            translatePIDToProcessObject: { _ in self.translateSelfProcessID },
            processObjectList: { self.processObjectIDs },
            processPID: { self.processPIDs[$0] },
            createProcessTap: { description in
                self.lastTapDescription = description
                self.events.append("createTap")
                if !self.createTapResults.isEmpty {
                    return self.createTapResults.removeFirst()
                }
                return self.createTapResult
            },
            destroyProcessTap: { tapID in
                self.events.append("destroyTap:\(tapID)")
                return noErr
            },
            tapUID: { _ in
                if !self.queuedTapUIDErrors.isEmpty {
                    throw self.queuedTapUIDErrors.removeFirst()
                }
                return self.tapUIDValue
            },
            tapFormat: { _ in self.tapFormat },
            createAggregateDevice: { description in
                self.lastAggregateDescription = description as? [String: Any]
                self.events.append("createAggregate")
                let result =
                    self.createAggregateResults.isEmpty
                    ? self.createAggregateResult
                    : self.createAggregateResults.removeFirst()
                if result.0 == noErr, result.1 != kAudioObjectUnknown {
                    self.createdAggregateIDs.insert(result.1)
                }
                return result
            },
            destroyAggregateDevice: { deviceID in
                self.events.append("destroyAggregate:\(deviceID)")
                return noErr
            },
            streamIDs: { _, scope in
                scope == kAudioDevicePropertyScopeOutput
                    ? self.aggregateOutputStreamIDs
                    : self.aggregateInputStreamIDs
            },
            streamVirtualFormat: { streamID in
                if let format = self.streamVirtualFormats[streamID] {
                    return format
                }
                throw AudioCaptureError.devicePropertyUnavailable(property: "streamVirtualFormat", status: -50)
            },
            deviceStreamFormat: { deviceID, _ in
                if !self.createdAggregateIDs.contains(deviceID), let format = self.baseDeviceOutputFormat {
                    return format
                }
                if self.createdAggregateIDs.contains(deviceID), let format = self.aggregateDeviceOutputFormat {
                    return format
                }
                throw AudioCaptureError.devicePropertyUnavailable(property: "deviceStreamFormat", status: -50)
            },
            deviceLatencyInfo: { _, fallbackSampleRate in
                CoreAudioDeviceLatencyInfo(
                    sampleRate: fallbackSampleRate,
                    bufferFrameSize: 256,
                    outputDeviceLatency: 64,
                    outputSafetyOffset: 32,
                    outputStreamLatency: 16
                )
            },
            createIOProcID: { _, ioProc, clientData in
                self.events.append("createIOProc")
                guard self.createIOProcStatus == noErr else {
                    return (self.createIOProcStatus, nil)
                }
                self.capturedIOProc = ioProc
                self.capturedClientData = clientData
                return (noErr, ioProc)
            },
            destroyIOProcID: { deviceID, _ in
                self.events.append("destroyIOProc:\(deviceID)")
                return noErr
            },
            startDevice: { _, _ in
                self.events.append("startDevice")
                return self.startDeviceStatus
            },
            stopDevice: { deviceID, _ in
                self.events.append("stopDevice:\(deviceID)")
                return noErr
            }
        )
    }
}

private func withMockAudioBufferList(
    buffers: [(channels: UInt32, samples: [Float])],
    body: (UnsafePointer<AudioBufferList>) -> Void
) {
    withMockMutableAudioBufferList(buffers: buffers) { mutablePointer, _ in
        body(UnsafePointer(mutablePointer))
    }
}

private func withMockMutableAudioBufferList(
    buffers: [(channels: UInt32, samples: [Float])],
    body: (UnsafeMutablePointer<AudioBufferList>, () -> [[Float]]) -> Void
) {
    let bufferCount = buffers.count
    let byteSize =
        MemoryLayout<AudioBufferList>.size + max(0, bufferCount - 1) * MemoryLayout<AudioBuffer>.stride
    let rawList = UnsafeMutableRawPointer.allocate(
        byteCount: byteSize,
        alignment: MemoryLayout<AudioBufferList>.alignment
    )
    defer { rawList.deallocate() }

    var allocated: [(UnsafeMutablePointer<Float>, Int)] = []
    defer {
        for (ptr, _) in allocated {
            ptr.deallocate()
        }
    }

    let listPointer = rawList.assumingMemoryBound(to: AudioBufferList.self)
    listPointer.pointee.mNumberBuffers = UInt32(bufferCount)
    let audioBuffers = UnsafeMutableAudioBufferListPointer(listPointer)
    for (index, item) in buffers.enumerated() {
        let ptr = UnsafeMutablePointer<Float>.allocate(capacity: max(1, item.samples.count))
        for (i, sample) in item.samples.enumerated() {
            ptr[i] = sample
        }
        allocated.append((ptr, item.samples.count))
        audioBuffers[index] = AudioBuffer(
            mNumberChannels: item.channels,
            mDataByteSize: UInt32(item.samples.count * MemoryLayout<Float>.size),
            mData: ptr
        )
    }

    body(listPointer) {
        allocated.map { ptr, count in
            Array(UnsafeBufferPointer(start: ptr, count: count))
        }
    }
}
