import CoreAudio
import Foundation
import PhaslitConcurrencyTestSupport
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitLocalization
import Testing

@testable import PhaslitLiveCapture

@Suite("ProcessTapAudioEngine Tests")
struct ProcessTapAudioEngineTests {
    @Test("Starts, tracks running state, and tears down cleanly on stop")
    func startAndStopLifecycle() throws {
        let outputDevice = AudioOutputDevice(id: 42, uid: "BuiltInSpeaker", name: "Speakers", sampleRate: 48_000)
        let backend = MockPassthroughBackend(outputDevice: outputDevice)
        let engine = ProcessTapAudioEngine(backend: backend)

        #expect(engine.state == .stopped)

        let returnedDevice = try engine.start(source: .systemAudio)
        #expect(returnedDevice == outputDevice)
        #expect(engine.state == .running(source: .systemAudio, outputDevice: outputDevice))
        #expect(backend.createdSessions.count == 1)
        #expect(backend.createdSessions[0].teardownCount == 0)

        engine.stop()
        #expect(engine.state == .stopped)
        #expect(backend.createdSessions[0].teardownCount == 1)

        // Subsequent stop is a safe no-op.
        engine.stop()
        #expect(backend.createdSessions[0].teardownCount == 1)
    }

    @Test("Switching sources tears down previous session before creating the new one")
    func switchingSourceTearsDownPreviousSession() throws {
        let outputDevice = AudioOutputDevice(id: 42, uid: "BuiltInSpeaker", name: "Speakers")
        let backend = MockPassthroughBackend(outputDevice: outputDevice)
        let engine = ProcessTapAudioEngine(backend: backend)

        let process = AudioProcess(
            id: 101,
            pid: 5_000,
            bundleID: "com.apple.Music",
            name: "Music",
            isRunning: true,
            isRunningOutput: true
        )

        try engine.start(source: .systemAudio)
        try engine.start(source: .process(process))

        #expect(backend.createdSessions.count == 2)
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(backend.createdSessions[1].teardownCount == 0)
        #expect(engine.state == .running(source: .process(process), outputDevice: outputDevice))
    }

    @Test("Failed source switch still tears down prior session and resets state to stopped")
    func failedStartResetsStateAndTearsDownOldSession() throws {
        let outputDevice = AudioOutputDevice(id: 42, uid: "BuiltInSpeaker", name: "Speakers")
        let backend = MockPassthroughBackend(outputDevice: outputDevice)
        let engine = ProcessTapAudioEngine(backend: backend)

        try engine.start(source: .systemAudio)
        backend.nextError = AudioCaptureError.tapCreationFailed(status: -1)

        #expect(throws: AudioCaptureError.tapCreationFailed(status: -1)) {
            try engine.start(source: .systemAudio)
        }
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(engine.state == .stopped)
    }

    @Test("Deallocating engine tears down active session automatically")
    func deinitTearsDownActiveSession() throws {
        let outputDevice = AudioOutputDevice(id: 42, uid: "BuiltInSpeaker", name: "Speakers")
        let backend = MockPassthroughBackend(outputDevice: outputDevice)

        do {
            let engine = ProcessTapAudioEngine(backend: backend)
            try engine.start(source: .systemAudio)
            #expect(backend.createdSessions.count == 1)
            #expect(backend.createdSessions[0].teardownCount == 0)
        }

        #expect(backend.createdSessions[0].teardownCount == 1)
    }

    @Test("AudioCaptureError formats OSStatus codes, classifies permissions, and provides recovery suggestions")
    func errorDescriptionsAndStatusFormatting() {
        let fourCCStatus = OSStatus(kAudioHardwareUnknownPropertyError)
        let formattedFourCC = AudioCaptureError.formatStatus(fourCCStatus)
        #expect(formattedFourCC.contains("who?"))

        let numericStatus: OSStatus = -1
        #expect(AudioCaptureError.formatStatus(numericStatus) == "OSStatus -1")

        #expect(AudioCaptureError.isPermissionStatus(OSStatus(kAudioHardwareIllegalOperationError)))
        #expect(AudioCaptureError.isPermissionStatus(OSStatus(kAudioDevicePermissionsError)))
        #expect(AudioCaptureError.isPermissionStatus(AudioCaptureError.authorizationDeniedStatus))
        #expect(!AudioCaptureError.isPermissionStatus(OSStatus(kAudioHardwareBadDeviceError)))

        #expect(AudioCaptureError.permissionDenied(status: nil).isLikelyPermissionError)
        #expect(AudioCaptureError.tapCreationFailed(status: -1).isLikelyPermissionError)
        #expect(!AudioCaptureError.noDefaultOutputDevice.isLikelyPermissionError)

        #expect(!AudioCaptureError.permissionDenied(status: nil).isRetryableOnReconfiguration)
        #expect(!AudioCaptureError.processNotFound(99).isRetryableOnReconfiguration)
        #expect(AudioCaptureError.noDefaultOutputDevice.isRetryableOnReconfiguration)
        #expect(AudioCaptureError.outputDeviceUnavailable(name: "DAC").isRetryableOnReconfiguration)

        let wrappedCaptureError = AudioCaptureError.wrap(AudioCaptureError.noDefaultOutputDevice)
        #expect(wrappedCaptureError == .noDefaultOutputDevice)
        let wrappedGenericError = AudioCaptureError.wrap(NSError(domain: "test", code: 7))
        if case .unexpected(let description) = wrappedGenericError {
            #expect(!description.isEmpty)
        } else {
            Issue.record("Expected non-AudioCaptureError to be wrapped in .unexpected")
        }

        let errorsWithExpectedTokens: [(AudioCaptureError, [String])] = [
            (.permissionDenied(status: OSStatus(kAudioHardwareIllegalOperationError)), []),
            (.permissionDenied(status: nil), []),
            (.noDefaultOutputDevice, []),
            (.outputDeviceUnavailable(name: "USB DAC"), ["USB DAC"]),
            (.devicePropertyUnavailable(property: "test", status: -1), ["test", "-1"]),
            (.selfProcessNotFound, []),
            (.processNotFound(99), ["99"]),
            (.tapCreationFailed(status: -1), ["-1"]),
            (.aggregateDeviceCreationFailed(status: -1), ["-1"]),
            (.unsupportedAudioFormat(description: "int16"), ["int16"]),
            (.ioProcCreationFailed(status: -1), ["-1"]),
            (.ioStartFailed(status: -1), ["-1"]),
            (.unexpected(description: "boom"), ["boom"]),
        ]
        for language in [PhaslitLanguage.en, .ja] {
            PhaslitL10n.withLanguage(language) {
                let permissionWithStatus = AudioCaptureError.permissionDenied(
                    status: OSStatus(kAudioHardwareIllegalOperationError)
                ).errorDescription
                let permissionWithoutStatus = AudioCaptureError.permissionDenied(status: nil).errorDescription
                #expect(permissionWithStatus != permissionWithoutStatus)

                for (error, expectedTokens) in errorsWithExpectedTokens {
                    let description = error.errorDescription ?? ""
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

        let permissionChecker = CoreAudioCapturePermissionChecker()
        #expect(permissionChecker.checkStatus() == .unknown)
        #expect(permissionChecker.systemSettingsURL?.scheme == "x-apple.systempreferences")
    }

    @Test("CoreAudioPassthroughBackend binds each session to a fresh SpatialIsolationProcessor sharing parameterStore")
    func backendParameterStoreFactoryCreatesFreshProcessors() {
        let initial = SpatialParameters(
            pan: -0.4, width: 0.5, mode: .isolate, depth: 0.9, monoMonitor: false, bypass: false)
        let store = SpatialParameterStore(initial: initial)
        let backend = CoreAudioPassthroughBackend(
            dspConfiguration: DSPConfiguration(),
            parameterStore: store
        )

        let first = backend.makeSpectralProcessor() as? SpatialIsolationProcessor
        let second = backend.makeSpectralProcessor() as? SpatialIsolationProcessor

        #expect(first != nil)
        #expect(second != nil)
        if let first, let second {
            #expect(first !== second)
            #expect(first.parameterStore === store)
            #expect(second.parameterStore === store)
            #expect(first.parameters == initial)

            let updated = SpatialParameters(
                pan: 0.75, width: 0.25, mode: .cut, depth: 0.5, monoMonitor: true, bypass: true)
            store.store(updated)
            #expect(first.parameters == updated)
            #expect(second.parameters == updated)
        }
    }

    @Test("CoreAudioPassthroughBackend connects SpatialSpectrumAnalyzer with resolved sampleRate")
    func backendConnectsSpectrumAnalyzerWithResolvedSampleRate() {
        let store = SpatialParameterStore()
        let spectrumBuffer = SpatialSpectrumBuffer()
        let backend = CoreAudioPassthroughBackend(
            dspConfiguration: DSPConfiguration(),
            parameterStore: store,
            spectrumBuffer: spectrumBuffer
        )

        let processor = backend.makeSpectralProcessor(sampleRate: 96_000.0) as? SpatialIsolationProcessor
        #expect(processor != nil)
        #expect(processor?.spectrumAnalyzer != nil)
        #expect(processor?.spectrumAnalyzer?.buffer === spectrumBuffer)
        #expect(processor?.spectrumAnalyzer?.sampleRate == 96_000.0)
    }

    @Test("Reinitializes cleanly when the default output device switches and ignores no-op notifications")
    func defaultOutputDeviceSwitchReinitializesSession() throws {
        let speakers = AudioOutputDevice(id: 10, uid: "BuiltInSpeakers", name: "MacBook Speakers", sampleRate: 48_000)
        let headphones = AudioOutputDevice(id: 20, uid: "AirPodsPro", name: "AirPods Pro", sampleRate: 44_100)

        let backend = MockPassthroughBackend(outputDevice: speakers)
        let monitorFactory = MockSessionMonitorFactory()
        let observedDevice = LockedBox<AudioOutputDevice?>(speakers)

        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0,
            maxReconfigurationRetries: 1,
            currentOutputDeviceProvider: { observedDevice.value }
        )

        let events = EventRecorder()
        engine.setEventHandler { event in
            events.record(event)
        }

        try engine.start(source: .systemAudio)
        #expect(monitorFactory.monitors.count == 1)

        // Spurious notification with identical output device should not trigger restart.
        monitorFactory.monitors[0].emit(.defaultOutputDeviceChanged)
        #expect(backend.createdSessions.count == 1)
        #expect(backend.createdSessions[0].teardownCount == 0)

        // Switch default output device to headphones.
        let recovered = DispatchSemaphore(value: 0)
        engine.setEventHandler { event in
            events.record(event)
            if case .reconfigured = event {
                recovered.signal()
            }
        }

        backend.outputDevice = headphones
        observedDevice.value = headphones
        monitorFactory.monitors[0].emit(.defaultOutputDeviceChanged)

        #expect(recovered.wait(timeout: .now() + 2.0) == .success)
        #expect(backend.createdSessions.count == 2)
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(backend.createdSessions[1].teardownCount == 0)
        #expect(monitorFactory.monitors.count == 2)
        #expect(monitorFactory.monitors[0].stopCount == 1)
        #expect(monitorFactory.monitors[1].stopCount == 0)
        #expect(engine.state == .running(source: .systemAudio, outputDevice: headphones))
        #expect(
            events.contains(.reconfigured(reason: .defaultOutputDeviceChanged, outputDevice: headphones))
        )
    }

    @Test("Reinitializes cleanly on output sample-rate changes and ignores unchanged rates")
    func sampleRateChangeReinitializesSession() throws {
        let rate48k = AudioOutputDevice(id: 30, uid: "USBDAC", name: "USB DAC", sampleRate: 48_000)
        let rate96k = AudioOutputDevice(id: 30, uid: "USBDAC", name: "USB DAC", sampleRate: 96_000)

        let backend = MockPassthroughBackend(outputDevice: rate48k)
        let monitorFactory = MockSessionMonitorFactory()
        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0,
            maxReconfigurationRetries: 1,
            currentOutputDeviceProvider: { rate48k }
        )

        try engine.start(source: .systemAudio)

        // Same sample rate notification is ignored.
        monitorFactory.monitors[0].emit(.outputDeviceSampleRateChanged(deviceID: 30, sampleRate: 48_000))
        #expect(backend.createdSessions.count == 1)

        // Sample rate changes to 96 kHz.
        let recovered = DispatchSemaphore(value: 0)
        let events = EventRecorder()
        engine.setEventHandler { event in
            events.record(event)
            if case .reconfigured = event {
                recovered.signal()
            }
        }

        backend.outputDevice = rate96k
        monitorFactory.monitors[0].emit(.outputDeviceSampleRateChanged(deviceID: 30, sampleRate: 96_000))

        #expect(recovered.wait(timeout: .now() + 2.0) == .success)
        #expect(backend.createdSessions.count == 2)
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(engine.state == .running(source: .systemAudio, outputDevice: rate96k))
        #expect(
            events.contains(
                .reconfigured(
                    reason: .sampleRateChanged(previous: 48_000, current: 96_000),
                    outputDevice: rate96k
                )
            )
        )
    }

    @Test("Disconnected output device tears down immediately and recovers via retry")
    func outputDeviceDisconnectTearsDownImmediatelyAndRecoversWithRetry() throws {
        let usbHeadset = AudioOutputDevice(id: 50, uid: "USBHeadset", name: "USB Headset", sampleRate: 48_000)
        let speakers = AudioOutputDevice(id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)

        let backend = MockPassthroughBackend(outputDevice: usbHeadset)
        let monitorFactory = MockSessionMonitorFactory()
        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0.02,
            reconfigurationRetryDelay: 0.01,
            maxReconfigurationRetries: 2,
            currentOutputDeviceProvider: { speakers }
        )

        try engine.start(source: .systemAudio)

        let recovered = DispatchSemaphore(value: 0)
        let events = EventRecorder()
        engine.setEventHandler { event in
            events.record(event)
            if case .reconfigured = event {
                recovered.signal()
            }
        }

        // First recovery attempt sees transient noDefaultOutputDevice, second succeeds on BuiltInSpeakers.
        backend.outputDevice = speakers
        backend.queuedErrors = [.noDefaultOutputDevice]
        monitorFactory.monitors[0].emit(.outputDeviceDisconnected(deviceID: 50))

        // Session is torn down synchronously on disconnect even before debounce completes.
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(engine.state.isReconfiguring)

        #expect(recovered.wait(timeout: .now() + 2.0) == .success)
        #expect(backend.startAttemptCount == 3)
        #expect(engine.state == .running(source: .systemAudio, outputDevice: speakers))
        #expect(events.contains(.reconfigured(reason: .outputDeviceDisconnected, outputDevice: speakers)))
    }

    @Test("Stops safely and emits reconfigurationFailed when retries exhaust or permission is denied")
    func reconfigurationFailureCleansUpAndStops() throws {
        let speakers = AudioOutputDevice(id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)
        let backend = MockPassthroughBackend(outputDevice: speakers)
        let monitorFactory = MockSessionMonitorFactory()
        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0,
            maxReconfigurationRetries: 1,
            currentOutputDeviceProvider: { nil }
        )

        try engine.start(source: .systemAudio)

        let failed = DispatchSemaphore(value: 0)
        let events = EventRecorder()
        engine.setEventHandler { event in
            events.record(event)
            if case .reconfigurationFailed = event {
                failed.signal()
            }
        }

        backend.queuedErrors = [
            .ioStartFailed(status: -1),
            .ioStartFailed(status: -1),
        ]
        monitorFactory.monitors[0].emit(.defaultOutputDeviceChanged)

        #expect(failed.wait(timeout: .now() + 2.0) == .success)
        #expect(engine.state == .stopped)
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(monitorFactory.monitors[0].stopCount == 1)
        #expect(
            events.contains(
                .reconfigurationFailed(
                    reason: .defaultOutputDeviceChanged,
                    error: .ioStartFailed(status: -1)
                )
            )
        )

        // Non-retryable permission error stops immediately without exhausting retries.
        try engine.start(source: .systemAudio)
        let permissionFailed = DispatchSemaphore(value: 0)
        let attemptsBefore = backend.startAttemptCount
        engine.setEventHandler { event in
            if case .reconfigurationFailed(_, let error) = event, error.isLikelyPermissionError {
                permissionFailed.signal()
            }
        }
        backend.queuedErrors = [
            .permissionDenied(status: OSStatus(kAudioHardwareIllegalOperationError))
        ]
        monitorFactory.monitors[1].emit(.outputDeviceConfigurationChanged(deviceID: 10))

        #expect(permissionFailed.wait(timeout: .now() + 2.0) == .success)
        #expect(backend.startAttemptCount == attemptsBefore + 1)
        #expect(engine.state == .stopped)
    }

    @Test("Automatically stops, cleans up, and notifies when the tapped application terminates")
    func targetProcessTerminationStopsAndResetsEngine() throws {
        let speakers = AudioOutputDevice(id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)
        let music = AudioProcess(
            id: 101,
            pid: 5_100,
            bundleID: "com.apple.Music",
            name: "Music",
            isRunning: true,
            isRunningOutput: true
        )

        let backend = MockPassthroughBackend(outputDevice: speakers)
        let monitorFactory = MockSessionMonitorFactory()
        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0
        )

        let events = EventRecorder()
        engine.setEventHandler { event in
            events.record(event)
        }

        try engine.start(source: .process(music))
        #expect(engine.state == .running(source: .process(music), outputDevice: speakers))

        monitorFactory.monitors[0].emit(.targetProcessTerminated(music))

        #expect(engine.state == .stopped)
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(monitorFactory.monitors[0].stopCount == 1)
        #expect(events.contains(.targetProcessTerminated(music)))

        // Late events from stale monitors are ignored after teardown.
        monitorFactory.monitors[0].emit(.defaultOutputDeviceChanged)
        #expect(engine.state == .stopped)
        #expect(backend.createdSessions.count == 1)
    }

    @Test("Manual stop during pending reconfiguration cancels recovery cleanly without session leaks")
    func manualStopCancelsPendingReconfiguration() throws {
        let speakers = AudioOutputDevice(id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)
        let headphones = AudioOutputDevice(id: 20, uid: "Headphones", name: "Headphones", sampleRate: 48_000)
        let backend = MockPassthroughBackend(outputDevice: speakers)
        let monitorFactory = MockSessionMonitorFactory()
        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0.08,
            reconfigurationRetryDelay: 0.05,
            currentOutputDeviceProvider: { headphones }
        )

        try engine.start(source: .systemAudio)
        backend.outputDevice = headphones
        monitorFactory.monitors[0].emit(.defaultOutputDeviceChanged)
        #expect(engine.state.isReconfiguring)

        engine.stop()
        #expect(engine.state == .stopped)
        #expect(backend.createdSessions[0].teardownCount == 1)

        // Wait past debounce interval to confirm no stray session was created.
        Thread.sleep(forTimeInterval: 0.12)
        #expect(backend.createdSessions.count == 1)
        #expect(engine.state == .stopped)
    }

    @Test("Switching DSPConfiguration updates active capture session in place without teardown")
    func updateDSPConfigurationUpdatesActiveSessionInPlace() throws {
        let outputDevice = AudioOutputDevice(id: 42, uid: "BuiltInSpeaker", name: "Speakers", sampleRate: 48_000)
        let backend = MockPassthroughBackend(outputDevice: outputDevice)
        let engine = ProcessTapAudioEngine(backend: backend)

        #expect(engine.dspConfiguration == .standard)
        #expect(engine.latencyMetrics == nil)

        // Updating while stopped updates configuration without starting a session.
        try engine.updateDSPConfiguration(.lowLatency)
        #expect(engine.dspConfiguration == .lowLatency)
        #expect(backend.createdSessions.isEmpty)

        // Start session with low-latency preset (FFT 1024).
        try engine.start(source: .systemAudio)
        #expect(backend.createdSessions.count == 1)
        let session = backend.createdSessions[0]
        let lowMetrics = try #require(engine.latencyMetrics)
        #expect(lowMetrics.fftSize == 1024)

        // Switch back to standard preset (FFT 2048) while running -> updated in place with zero teardowns,
        // preserving the active Process Tap / Aggregate Device and increasing latency by ~21.33 ms.
        try engine.updateDSPConfiguration(.standard)
        #expect(backend.createdSessions.count == 1)
        #expect(session.teardownCount == 0)
        #expect(session.inPlaceDSPUpdateCount == 1)
        #expect(engine.state == .running(source: .systemAudio, outputDevice: outputDevice))
        let stdMetrics = try #require(engine.latencyMetrics)
        #expect(stdMetrics.fftSize == 2048)
        let deltaMs = (stdMetrics.totalAddedLatencySeconds - lowMetrics.totalAddedLatencySeconds) * 1_000.0
        #expect(abs(deltaMs - 21.333_333) < 1e-3)

        // Failed in-place update rolls back backend configuration while keeping the active session running.
        session.nextDSPUpdateError = AudioCaptureError.unsupportedAudioFormat(description: "simulated pipeline failure")
        #expect(throws: AudioCaptureError.unsupportedAudioFormat(description: "simulated pipeline failure")) {
            try engine.updateDSPConfiguration(.lowLatency)
        }
        #expect(engine.dspConfiguration == .standard)
        #expect(engine.state == .running(source: .systemAudio, outputDevice: outputDevice))
        #expect(session.teardownCount == 0)
        #expect(engine.latencyMetrics?.fftSize == 2048)

        // Invalid DSP configuration is rejected without altering current configuration.
        #expect(throws: AudioCaptureError.self) {
            try engine.updateDSPConfiguration(DSPConfiguration(fftSize: 1000, hopSize: 256))
        }
        #expect(engine.dspConfiguration == .standard)
        #expect(session.teardownCount == 0)
    }

    @Test("Switching DSPConfiguration falls back to session restart when session does not support in-place updates")
    func updateDSPConfigurationFallsBackToRestartForUnsupportedSession() throws {
        let outputDevice = AudioOutputDevice(id: 42, uid: "BuiltInSpeaker", name: "Speakers", sampleRate: 48_000)
        let backend = MockPassthroughBackend(outputDevice: outputDevice)
        backend.supportsInPlaceDSPUpdate = false
        let engine = ProcessTapAudioEngine(backend: backend)

        try engine.start(source: .systemAudio)
        #expect(backend.createdSessions.count == 1)
        #expect(engine.latencyMetrics?.fftSize == 2048)

        try engine.updateDSPConfiguration(.lowLatency)
        #expect(backend.createdSessions.count == 2)
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(backend.createdSessions[1].teardownCount == 0)
        #expect(engine.latencyMetrics?.fftSize == 1024)

        // Failed fallback restart rolls back backend configuration.
        backend.nextError = AudioCaptureError.ioStartFailed(status: -1)
        #expect(throws: AudioCaptureError.ioStartFailed(status: -1)) {
            try engine.updateDSPConfiguration(.standard)
        }
        #expect(engine.dspConfiguration == .lowLatency)
        #expect(engine.state == .stopped)
        #expect(engine.latencyMetrics == nil)
    }

    @Test("Switching DSPConfiguration while reconfiguring preserves pending reconfiguration and applies new FFT size")
    func updateDSPConfigurationWhileReconfiguring() throws {
        let speakers = AudioOutputDevice(id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)
        let headphones = AudioOutputDevice(id: 20, uid: "AirPods", name: "AirPods", sampleRate: 48_000)
        let backend = MockPassthroughBackend(outputDevice: speakers)
        let monitorFactory = MockSessionMonitorFactory()
        let observedDevice = LockedBox<AudioOutputDevice?>(speakers)

        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0.08,
            reconfigurationRetryDelay: 0.05,
            currentOutputDeviceProvider: { observedDevice.value }
        )

        let reconfigured = DispatchSemaphore(value: 0)
        engine.setEventHandler { event in
            if case .reconfigured = event {
                reconfigured.signal()
            }
        }

        try engine.start(source: .systemAudio)
        #expect(backend.createdSessions.count == 1)

        backend.outputDevice = headphones
        observedDevice.value = headphones
        monitorFactory.monitors[0].emit(.defaultOutputDeviceChanged)
        #expect(engine.state.isReconfiguring)

        // Switching FFT size during debounce updates the active session in place and does not
        // interrupt the pending reconfiguration.
        try engine.updateDSPConfiguration(.lowLatency)
        #expect(engine.state.isReconfiguring)
        #expect(backend.createdSessions.count == 1)
        #expect(backend.createdSessions[0].inPlaceDSPUpdateCount == 1)

        #expect(reconfigured.wait(timeout: .now() + 2.0) == .success)
        #expect(backend.createdSessions.count == 2)
        #expect(engine.dspConfiguration == .lowLatency)
        #expect(engine.latencyMetrics?.fftSize == 1024)
    }

    @Test("Exposes pitchTranspose and pitchShiftLatencyInfo across lifecycle and automatic reinitialization")
    func pitchTransposeAndLatencyLifecycle() throws {
        let speakers = AudioOutputDevice(id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)
        let headphones = AudioOutputDevice(id: 20, uid: "AirPods", name: "AirPods", sampleRate: 44_100)
        let backend = MockPassthroughBackend(outputDevice: speakers)
        let monitorFactory = MockSessionMonitorFactory()
        let observedDevice = LockedBox<AudioOutputDevice?>(speakers)

        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0,
            maxReconfigurationRetries: 1,
            currentOutputDeviceProvider: { observedDevice.value }
        )

        #expect(engine.isPitchTransposeEnabled == false)
        #expect(engine.pitchTranspose == .zero)
        #expect(engine.pitchShiftLatencyInfo == nil)

        try engine.start(source: .systemAudio)
        let zeroInfo = try #require(engine.pitchShiftLatencyInfo)
        #expect(zeroInfo.isActive == false)
        #expect(zeroInfo.activeLatencySeconds == 0)
        let zeroMetrics = try #require(engine.latencyMetrics)
        #expect(!zeroMetrics.isPitchShiftActive)
        #expect(zeroMetrics.pitchShiftLatencySeconds == 0)

        // Changing semitones while disabled keeps the stage bypassed.
        engine.setPitchTranspose(PitchTranspose(semitones: -4))
        #expect(engine.pitchTranspose == PitchTranspose(semitones: -4))
        #expect(engine.isPitchTransposeEnabled == false)
        #expect(engine.pitchShiftLatencyInfo?.isActive == false)

        // Enabling activates the stage and includes lookahead latency.
        engine.setPitchTransposeEnabled(true)
        #expect(engine.isPitchTransposeEnabled == true)
        let active48k = try #require(engine.pitchShiftLatencyInfo)
        #expect(active48k.isActive == true)
        #expect(abs(active48k.activeLatencySeconds - (4096.0 / 48_000.0)) < 1e-6)
        let activeMetrics48k = try #require(engine.latencyMetrics)
        #expect(activeMetrics48k.isPitchShiftActive)
        #expect(abs(activeMetrics48k.pitchShiftLatencySeconds - (4096.0 / 48_000.0)) < 1e-6)
        #expect(
            abs(
                activeMetrics48k.totalAddedLatencySeconds
                    - (zeroMetrics.totalAddedLatencySeconds + 4096.0 / 48_000.0)
            ) < 1e-6
        )

        // Output device / sample-rate reconfiguration preserves enabled state and semitones.
        let reconfigured = DispatchSemaphore(value: 0)
        engine.setEventHandler { event in
            if case .reconfigured = event {
                reconfigured.signal()
            }
        }
        backend.outputDevice = headphones
        observedDevice.value = headphones
        monitorFactory.monitors[0].emit(.defaultOutputDeviceChanged)
        #expect(reconfigured.wait(timeout: .now() + 2.0) == .success)

        #expect(engine.isPitchTransposeEnabled == true)
        #expect(engine.pitchTranspose == PitchTranspose(semitones: -4))
        let active44k = try #require(engine.pitchShiftLatencyInfo)
        #expect(active44k.isActive == true)
        #expect(abs(active44k.activeLatencySeconds - (4096.0 / 44_100.0)) < 1e-6)
        let activeMetrics44k = try #require(engine.latencyMetrics)
        #expect(activeMetrics44k.isPitchShiftActive)
        #expect(abs(activeMetrics44k.pitchShiftLatencySeconds - (4096.0 / 44_100.0)) < 1e-6)

        // DSPConfiguration reinitialization also preserves enabled state and semitones.
        try engine.updateDSPConfiguration(.lowLatency)
        #expect(engine.isPitchTransposeEnabled == true)
        #expect(engine.pitchTranspose == PitchTranspose(semitones: -4))
        #expect(engine.pitchShiftLatencyInfo?.isActive == true)
        #expect(engine.latencyMetrics?.isPitchShiftActive == true)

        // Returning to 0 semitones while enabled keeps the stage active (non-bypassed).
        engine.setPitchTranspose(.zero)
        #expect(engine.isPitchTransposeEnabled == true)
        let zeroActiveInfo = try #require(engine.pitchShiftLatencyInfo)
        #expect(zeroActiveInfo.isActive == true)
        #expect(abs(zeroActiveInfo.activeLatencySeconds - (4096.0 / 44_100.0)) < 1e-6)
        let zeroActiveMetrics = try #require(engine.latencyMetrics)
        #expect(zeroActiveMetrics.isPitchShiftActive)
        #expect(abs(zeroActiveMetrics.pitchShiftLatencySeconds - (4096.0 / 44_100.0)) < 1e-6)

        // Disabling bypasses the stage while preserving semitones.
        engine.setPitchTranspose(PitchTranspose(semitones: 3))
        engine.setPitchTransposeEnabled(false)
        #expect(engine.isPitchTransposeEnabled == false)
        #expect(engine.pitchTranspose == PitchTranspose(semitones: 3))
        let bypassedInfo = try #require(engine.pitchShiftLatencyInfo)
        #expect(bypassedInfo.isActive == false)
        #expect(bypassedInfo.activeLatencySeconds == 0)
        let resetMetrics = try #require(engine.latencyMetrics)
        #expect(!resetMetrics.isPitchShiftActive)
        #expect(resetMetrics.pitchShiftLatencySeconds == 0)

        engine.stop()
        #expect(engine.pitchShiftLatencyInfo == nil)
    }

    @Test("Explicit output device selection ignores default output changes while preserving device monitoring")
    func explicitOutputDeviceIgnoresDefaultChanges() throws {
        let speakers = AudioOutputDevice(
            id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000, isDefault: true
        )
        let usbDAC = AudioOutputDevice(
            id: 20, uid: "USB-DAC", name: "USB DAC", sampleRate: 48_000, isDefault: false
        )
        let usbDAC96k = AudioOutputDevice(
            id: 20, uid: "USB-DAC", name: "USB DAC", sampleRate: 96_000, isDefault: false
        )
        let headphones = AudioOutputDevice(
            id: 30, uid: "Headphones", name: "Headphones", sampleRate: 48_000, isDefault: true
        )

        let backend = MockPassthroughBackend(outputDevice: speakers, availableDevices: [speakers, usbDAC])
        let monitorFactory = MockSessionMonitorFactory()
        let observedDefault = LockedBox<AudioOutputDevice?>(speakers)
        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            outputDeviceSelection: .device(uid: "USB-DAC"),
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0,
            currentOutputDeviceProvider: { observedDefault.value }
        )

        #expect(engine.outputDeviceSelection == .device(uid: "USB-DAC"))

        let startedDevice = try engine.start(source: .systemAudio)
        #expect(startedDevice == usbDAC)
        #expect(engine.state == .running(source: .systemAudio, outputDevice: usbDAC))
        #expect(backend.recordedSelections == [.device(uid: "USB-DAC")])
        #expect(monitorFactory.followDefaultFlags == [false])

        // OS default output switch must be ignored when pinned to an explicit UID.
        observedDefault.value = headphones
        backend.outputDevice = headphones
        monitorFactory.monitors[0].emit(.defaultOutputDeviceChanged)
        #expect(backend.createdSessions.count == 1)
        #expect(engine.state == .running(source: .systemAudio, outputDevice: usbDAC))

        // Sample rate change on the pinned device still triggers reconfiguration on the same UID.
        let reconfigured = DispatchSemaphore(value: 0)
        engine.setEventHandler { event in
            if case .reconfigured = event {
                reconfigured.signal()
            }
        }
        backend.availableDevices = [headphones, usbDAC96k]
        monitorFactory.monitors[0].emit(.outputDeviceSampleRateChanged(deviceID: 20, sampleRate: 96_000))

        #expect(reconfigured.wait(timeout: .now() + 2.0) == .success)
        #expect(backend.createdSessions.count == 2)
        #expect(backend.recordedSelections == [.device(uid: "USB-DAC"), .device(uid: "USB-DAC")])
        #expect(monitorFactory.followDefaultFlags == [false, false])
        #expect(engine.outputDeviceSelection == .device(uid: "USB-DAC"))
        #expect(engine.state == .running(source: .systemAudio, outputDevice: usbDAC96k))
    }

    @Test("Switching outputDeviceSelection while running debounces and preserves source, DSP, and pitch shift")
    func liveOutputDeviceSwitchPreservesStateAndDebounces() throws {
        let speakers = AudioOutputDevice(
            id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000, isDefault: true
        )
        let usbDAC = AudioOutputDevice(
            id: 20, uid: "USB-DAC", name: "USB DAC", sampleRate: 48_000, isDefault: false
        )
        let headphones = AudioOutputDevice(
            id: 30, uid: "Headphones", name: "Headphones", sampleRate: 44_100, isDefault: false
        )
        let process = AudioProcess(
            id: 101,
            pid: 5_000,
            bundleID: "com.example.daw",
            name: "Example DAW",
            isRunning: true,
            isRunningOutput: true
        )

        let backend = MockPassthroughBackend(
            outputDevice: speakers,
            availableDevices: [speakers, usbDAC, headphones]
        )
        let monitorFactory = MockSessionMonitorFactory()
        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0.04,
            reconfigurationRetryDelay: 0
        )

        // Configure DSP and pitch shift before starting.
        try engine.updateDSPConfiguration(.lowLatency)
        engine.setPitchTranspose(PitchTranspose(semitones: -3))
        engine.setPitchTransposeEnabled(true)

        // Selecting same value while stopped is a no-op; changing while stopped does not start.
        engine.setOutputDeviceSelection(.systemDefault)
        #expect(backend.createdSessions.isEmpty)

        try engine.start(source: .process(process))
        #expect(engine.state == .running(source: .process(process), outputDevice: speakers))
        #expect(monitorFactory.followDefaultFlags == [true])

        let reconfigured = DispatchSemaphore(value: 0)
        let events = EventRecorder()
        engine.setEventHandler { event in
            events.record(event)
            if case .reconfigured = event {
                reconfigured.signal()
            }
        }

        // Rapid consecutive switches coalesce into a single reconfiguration to the latest selection.
        engine.setOutputDeviceSelection(.device(uid: "USB-DAC"))
        engine.setOutputDeviceSelection(.device(uid: "Headphones"))
        #expect(engine.state == .reconfiguring(source: .process(process), reason: .outputDeviceSelectionChanged))

        #expect(reconfigured.wait(timeout: .now() + 2.0) == .success)
        #expect(backend.createdSessions.count == 2)
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(backend.recordedSelections == [.systemDefault, .device(uid: "Headphones")])
        #expect(monitorFactory.followDefaultFlags == [true, false])
        #expect(engine.outputDeviceSelection == .device(uid: "Headphones"))
        #expect(engine.state == .running(source: .process(process), outputDevice: headphones))
        #expect(engine.dspConfiguration == .lowLatency)
        #expect(engine.latencyMetrics?.fftSize == 1024)
        #expect(engine.isPitchTransposeEnabled == true)
        #expect(engine.pitchTranspose == PitchTranspose(semitones: -3))
        #expect(
            events.contains(.reconfigured(reason: .outputDeviceSelectionChanged, outputDevice: headphones))
        )
    }

    @Test("Startup with unavailable explicit UID falls back to system default and notifies")
    func startupWithUnavailableExplicitUIDFallsBackAndNotifies() throws {
        let speakers = AudioOutputDevice(
            id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000, isDefault: true
        )
        let backend = MockPassthroughBackend(outputDevice: speakers, availableDevices: [speakers])
        let monitorFactory = MockSessionMonitorFactory()
        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0
        )

        let events = EventRecorder()
        engine.setEventHandler { event in
            events.record(event)
        }

        engine.setOutputDeviceSelection(.device(uid: "Unplugged-DAC"))
        let activeDevice = try engine.start(source: .systemAudio)

        #expect(activeDevice == speakers)
        #expect(engine.outputDeviceSelection == .systemDefault)
        #expect(engine.state == .running(source: .systemAudio, outputDevice: speakers))
        #expect(monitorFactory.followDefaultFlags == [true])
        #expect(
            events.contains(
                .outputDeviceFallbackToSystemDefault(
                    unavailableDeviceUID: "Unplugged-DAC",
                    fallbackDevice: speakers
                )
            )
        )
    }

    @Test("Switching between systemDefault and the same effective device skips reconfiguration")
    func sameEffectiveDeviceSwitchSkipsReconfiguration() throws {
        let speakers = AudioOutputDevice(
            id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000, isDefault: true
        )
        let headphones = AudioOutputDevice(
            id: 20, uid: "Headphones", name: "Headphones", sampleRate: 48_000, isDefault: false
        )
        let backend = MockPassthroughBackend(outputDevice: speakers, availableDevices: [speakers, headphones])
        let monitorFactory = MockSessionMonitorFactory()
        let observedDefault = LockedBox<AudioOutputDevice?>(speakers)
        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0,
            currentOutputDeviceProvider: { observedDefault.value }
        )

        try engine.start(source: .systemAudio)
        #expect(backend.createdSessions.count == 1)
        #expect(monitorFactory.followDefaultFlags == [true])

        // Pin to the same speakers -> no teardown/restart, only stops following OS default.
        engine.setOutputDeviceSelection(.device(uid: speakers.uid))
        #expect(engine.outputDeviceSelection == .device(uid: speakers.uid))
        #expect(engine.state == .running(source: .systemAudio, outputDevice: speakers))
        #expect(backend.createdSessions.count == 1)
        #expect(backend.createdSessions[0].teardownCount == 0)
        #expect(monitorFactory.followDefaultFlags == [true, false])

        // Switch back to .systemDefault while OS default is still speakers -> still no restart.
        engine.setOutputDeviceSelection(.systemDefault)
        #expect(engine.outputDeviceSelection == .systemDefault)
        #expect(backend.createdSessions.count == 1)
        #expect(backend.createdSessions[0].teardownCount == 0)
        #expect(monitorFactory.followDefaultFlags == [true, false, true])

        // If OS default moves to headphones while pinned to speakers, switching back to .systemDefault reconfigures.
        engine.setOutputDeviceSelection(.device(uid: speakers.uid))
        #expect(backend.createdSessions.count == 1)
        observedDefault.value = headphones
        backend.outputDevice = headphones

        let reconfigured = DispatchSemaphore(value: 0)
        engine.setEventHandler { event in
            if case .reconfigured = event {
                reconfigured.signal()
            }
        }
        engine.setOutputDeviceSelection(.systemDefault)
        #expect(reconfigured.wait(timeout: .now() + 2.0) == .success)
        #expect(backend.createdSessions.count == 2)
        #expect(engine.state == .running(source: .systemAudio, outputDevice: headphones))
        engine.stop()
    }

    @Test(
        "Switching to a different output device fades out, detaches Process Tap, reuses it, and invalidates on failure")
    func outputDeviceSwitchReusesDetachedTapAndInvalidatesOnFailure() throws {
        let speakers = AudioOutputDevice(
            id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000, isDefault: true
        )
        let headphones = AudioOutputDevice(
            id: 20, uid: "Headphones", name: "Headphones", sampleRate: 48_000, isDefault: false
        )

        let lifecycle = LockedBox<[String]>([])
        let backend = MockPassthroughBackend(outputDevice: speakers, availableDevices: [speakers, headphones])
        backend.onLifecycleEvent = { event in
            lifecycle.withLock { $0.append(event) }
        }
        let monitorFactory = MockSessionMonitorFactory()
        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0,
            maxReconfigurationRetries: 0
        )

        try engine.start(source: .systemAudio)
        lifecycle.value = []

        let reconfigured = DispatchSemaphore(value: 0)
        engine.setEventHandler { event in
            if case .reconfigured = event {
                reconfigured.signal()
            }
        }
        engine.setOutputDeviceSelection(.device(uid: headphones.uid))
        #expect(reconfigured.wait(timeout: .now() + 2.0) == .success)

        // Old session fades out to silence and detaches its tap before replacement starts with that tap.
        #expect(
            lifecycle.value == [
                "beginMutedHandoff",
                "waitUntilMutedHandoffSilent",
                "teardownAndDetachReusableTap",
                "startSession(reusedTap)",
            ]
        )
        #expect(backend.createdSessions[0].beginMutedHandoffCount == 1)
        #expect(backend.createdSessions[0].teardownCount == 1)
        let firstDetachedTap = try #require(backend.createdSessions[0].detachedTap)
        #expect(firstDetachedTap.invalidateCount == 0)
        #expect(backend.receivedReusedTaps[1] === firstDetachedTap)
        #expect(backend.createdSessions[1].teardownCount == 0)

        // When replacement startSession fails, the detached tap is invalidated cleanly.
        lifecycle.value = []
        let failed = DispatchSemaphore(value: 0)
        engine.setEventHandler { event in
            if case .reconfigurationFailed = event {
                failed.signal()
            }
        }
        backend.nextError = AudioCaptureError.ioStartFailed(status: -1)
        engine.setOutputDeviceSelection(.systemDefault)
        #expect(failed.wait(timeout: .now() + 2.0) == .success)
        #expect(
            lifecycle.value == [
                "beginMutedHandoff",
                "waitUntilMutedHandoffSilent",
                "teardownAndDetachReusableTap",
                "startSession(reusedTap)",
                "invalidateTap",
            ]
        )
        let secondDetachedTap = try #require(backend.createdSessions[1].detachedTap)
        #expect(secondDetachedTap.invalidateCount == 1)
        #expect(engine.state == .stopped)
    }

    @Test("Disconnect recovery retains detached Process Tap across retry and invalidates on stop or restart")
    func disconnectRetainsTapAcrossRetryAndInvalidatesOnStopOrRestart() throws {
        let speakers = AudioOutputDevice(
            id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000, isDefault: true
        )
        let usbDAC = AudioOutputDevice(
            id: 20, uid: "USB-DAC", name: "USB DAC", sampleRate: 48_000, isDefault: false
        )

        // 1. Disconnected device detaches tap immediately and reuses the same tap across a retryable failure.
        do {
            let backend = MockPassthroughBackend(outputDevice: speakers, availableDevices: [speakers, usbDAC])
            let monitorFactory = MockSessionMonitorFactory()
            let engine = ProcessTapAudioEngine(
                backend: backend,
                monitorFactory: monitorFactory,
                outputDeviceSelection: .device(uid: "USB-DAC"),
                reconfigurationDebounceInterval: 0.02,
                reconfigurationRetryDelay: 0.01,
                maxReconfigurationRetries: 2
            )

            try engine.start(source: .systemAudio)
            let recovered = DispatchSemaphore(value: 0)
            engine.setEventHandler { event in
                if case .stateChanged(.running) = event {
                    recovered.signal()
                }
            }

            backend.availableDevices = [speakers]
            backend.queuedErrors = [.noDefaultOutputDevice]
            monitorFactory.monitors[0].emit(.outputDeviceDisconnected(deviceID: 20))

            let detachedTap = try #require(backend.createdSessions[0].detachedTap)
            #expect(detachedTap.invalidateCount == 0)

            #expect(recovered.wait(timeout: .now() + 2.0) == .success)
            #expect(detachedTap.invalidateCount == 0)
            #expect(backend.receivedReusedTaps.count == 3)
            #expect(backend.receivedReusedTaps[1] === detachedTap)
            #expect(backend.receivedReusedTaps[2] === detachedTap)
            engine.stop()
        }

        // 2. Manual stop during disconnect debounce invalidates the retained tap.
        do {
            let backend = MockPassthroughBackend(outputDevice: speakers, availableDevices: [speakers, usbDAC])
            let monitorFactory = MockSessionMonitorFactory()
            let engine = ProcessTapAudioEngine(
                backend: backend,
                monitorFactory: monitorFactory,
                outputDeviceSelection: .device(uid: "USB-DAC"),
                reconfigurationDebounceInterval: 0.1,
                reconfigurationRetryDelay: 0
            )

            try engine.start(source: .systemAudio)
            monitorFactory.monitors[0].emit(.outputDeviceDisconnected(deviceID: 20))
            let detachedTap = try #require(backend.createdSessions[0].detachedTap)
            #expect(detachedTap.invalidateCount == 0)

            engine.stop()
            #expect(detachedTap.invalidateCount == 1)
        }

        // 3. Starting a new source during disconnect debounce invalidates the retained tap.
        do {
            let backend = MockPassthroughBackend(outputDevice: speakers, availableDevices: [speakers, usbDAC])
            let monitorFactory = MockSessionMonitorFactory()
            let engine = ProcessTapAudioEngine(
                backend: backend,
                monitorFactory: monitorFactory,
                outputDeviceSelection: .device(uid: "USB-DAC"),
                reconfigurationDebounceInterval: 0.1,
                reconfigurationRetryDelay: 0
            )

            try engine.start(source: .systemAudio)
            monitorFactory.monitors[0].emit(.outputDeviceDisconnected(deviceID: 20))
            let detachedTap = try #require(backend.createdSessions[0].detachedTap)
            #expect(detachedTap.invalidateCount == 0)

            let process = AudioProcess(
                id: 101,
                pid: 5_000,
                bundleID: "com.example.synth",
                name: "Synth",
                isRunning: true,
                isRunningOutput: true
            )
            try engine.start(source: .process(process))
            #expect(detachedTap.invalidateCount == 1)
            #expect(backend.receivedReusedTaps[1] == nil)
            engine.stop()
        }
    }

    @Test("Retry after the backend destroyed the reused tap recovers without extra invalidation by the engine")
    func retryAfterBackendDestroyedReusedTapRecovers() throws {
        let speakers = AudioOutputDevice(
            id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000, isDefault: true
        )
        let usbDAC = AudioOutputDevice(
            id: 20, uid: "USB-DAC", name: "USB DAC", sampleRate: 48_000, isDefault: false
        )
        let backend = MockPassthroughBackend(outputDevice: speakers, availableDevices: [speakers, usbDAC])
        let monitorFactory = MockSessionMonitorFactory()
        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            outputDeviceSelection: .device(uid: "USB-DAC"),
            reconfigurationDebounceInterval: 0.02,
            reconfigurationRetryDelay: 0.01,
            maxReconfigurationRetries: 2
        )

        try engine.start(source: .systemAudio)
        let recovered = DispatchSemaphore(value: 0)
        engine.setEventHandler { event in
            if case .stateChanged(.running) = event {
                recovered.signal()
            }
        }

        backend.availableDevices = [speakers]
        backend.invalidatesReusedTapOnQueuedError = true
        backend.queuedErrors = [.aggregateDeviceCreationFailed(status: -1)]
        monitorFactory.monitors[0].emit(.outputDeviceDisconnected(deviceID: 20))

        let detachedTap = try #require(backend.createdSessions[0].detachedTap)
        #expect(recovered.wait(timeout: .now() + 2.0) == .success)
        #expect(backend.receivedReusedTaps.count == 3)
        #expect(backend.receivedReusedTaps[1] === detachedTap)
        #expect(backend.receivedReusedTaps[2] === detachedTap)
        #expect(detachedTap.invalidateCount == 1)

        engine.stop()
        #expect(detachedTap.invalidateCount == 1)
    }

    @Test("Disconnecting an explicit output device falls back to system default and notifies")
    func explicitOutputDeviceDisconnectFallsBackToSystemDefault() throws {
        let speakers = AudioOutputDevice(
            id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000, isDefault: true
        )
        let usbDAC = AudioOutputDevice(
            id: 20, uid: "USB-DAC", name: "USB DAC", sampleRate: 48_000, isDefault: false
        )
        let backend = MockPassthroughBackend(outputDevice: speakers, availableDevices: [speakers, usbDAC])
        let monitorFactory = MockSessionMonitorFactory()
        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            outputDeviceSelection: .device(uid: "USB-DAC"),
            reconfigurationDebounceInterval: 0.02,
            reconfigurationRetryDelay: 0
        )

        try engine.start(source: .systemAudio)
        #expect(engine.state == .running(source: .systemAudio, outputDevice: usbDAC))
        #expect(monitorFactory.followDefaultFlags == [false])

        let recovered = DispatchSemaphore(value: 0)
        let events = EventRecorder()
        engine.setEventHandler { event in
            events.record(event)
            if case .stateChanged(.running) = event {
                recovered.signal()
            }
        }

        backend.availableDevices = [speakers]
        monitorFactory.monitors[0].emit(.outputDeviceDisconnected(deviceID: 20))

        // Session is torn down synchronously on disconnect and selection transitions to systemDefault.
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(engine.outputDeviceSelection == .systemDefault)

        #expect(recovered.wait(timeout: .now() + 2.0) == .success)
        #expect(engine.state == .running(source: .systemAudio, outputDevice: speakers))
        #expect(monitorFactory.followDefaultFlags == [false, true])
        let recorded = events.snapshot
        let reconfiguredIndex = recorded.firstIndex(
            of: .reconfigured(reason: .outputDeviceDisconnected, outputDevice: speakers)
        )
        let fallbackIndex = recorded.firstIndex(
            of: .outputDeviceFallbackToSystemDefault(
                unavailableDeviceUID: "USB-DAC",
                fallbackDevice: speakers
            )
        )
        #expect(reconfiguredIndex != nil)
        #expect(fallbackIndex != nil)
        if let reconfiguredIndex, let fallbackIndex {
            #expect(reconfiguredIndex < fallbackIndex)
        }
    }

    @Test("Switching to unavailable explicit UID while running falls back to system default and notifies")
    func switchingToUnavailableExplicitUIDWhileRunningFallsBack() throws {
        let speakers = AudioOutputDevice(
            id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000, isDefault: true
        )
        let backend = MockPassthroughBackend(outputDevice: speakers, availableDevices: [speakers])
        let monitorFactory = MockSessionMonitorFactory()
        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0
        )

        try engine.start(source: .systemAudio)

        let reconfigured = DispatchSemaphore(value: 0)
        let events = EventRecorder()
        engine.setEventHandler { event in
            events.record(event)
            if case .stateChanged(.running) = event {
                reconfigured.signal()
            }
        }

        engine.setOutputDeviceSelection(.device(uid: "Ghost-DAC"))
        #expect(reconfigured.wait(timeout: .now() + 2.0) == .success)
        #expect(engine.outputDeviceSelection == .systemDefault)
        #expect(engine.state == .running(source: .systemAudio, outputDevice: speakers))
        #expect(monitorFactory.followDefaultFlags == [true, true])
        let recorded = events.snapshot
        let reconfiguredIndex = recorded.firstIndex(
            of: .reconfigured(reason: .outputDeviceSelectionChanged, outputDevice: speakers)
        )
        let fallbackIndex = recorded.firstIndex(
            of: .outputDeviceFallbackToSystemDefault(
                unavailableDeviceUID: "Ghost-DAC",
                fallbackDevice: speakers
            )
        )
        #expect(reconfiguredIndex != nil)
        #expect(fallbackIndex != nil)
        if let reconfiguredIndex, let fallbackIndex {
            #expect(reconfiguredIndex < fallbackIndex)
        }
    }

    @Test("Disconnect recovery preserves reason and fallback notice despite trailing HAL notifications")
    func disconnectRecoveryIgnoresTrailingSameDeviceNotifications() throws {
        let speakers = AudioOutputDevice(
            id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000, isDefault: true
        )
        let usbDAC = AudioOutputDevice(
            id: 20, uid: "USB-DAC", name: "USB DAC", sampleRate: 48_000, isDefault: false
        )
        let backend = MockPassthroughBackend(outputDevice: speakers, availableDevices: [speakers, usbDAC])
        let monitorFactory = MockSessionMonitorFactory()
        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            outputDeviceSelection: .device(uid: "USB-DAC"),
            reconfigurationDebounceInterval: 0.04,
            reconfigurationRetryDelay: 0
        )

        try engine.start(source: .systemAudio)

        let recovered = DispatchSemaphore(value: 0)
        let events = EventRecorder()
        engine.setEventHandler { event in
            events.record(event)
            if case .stateChanged(.running) = event {
                recovered.signal()
            }
        }

        backend.availableDevices = [speakers]
        monitorFactory.monitors[0].emit(.outputDeviceDisconnected(deviceID: 20))
        // Trailing HAL notifications from the same dying device must not overwrite disconnect recovery.
        monitorFactory.monitors[0].emit(.outputDeviceConfigurationChanged(deviceID: 20))
        monitorFactory.monitors[0].emit(.outputDeviceSampleRateChanged(deviceID: 20, sampleRate: 0))

        #expect(recovered.wait(timeout: .now() + 2.0) == .success)
        #expect(engine.outputDeviceSelection == .systemDefault)
        #expect(engine.state == .running(source: .systemAudio, outputDevice: speakers))
        #expect(monitorFactory.followDefaultFlags == [false, true])
        let recorded = events.snapshot
        let reconfiguredIndex = recorded.firstIndex(
            of: .reconfigured(reason: .outputDeviceDisconnected, outputDevice: speakers)
        )
        let fallbackIndex = recorded.firstIndex(
            of: .outputDeviceFallbackToSystemDefault(
                unavailableDeviceUID: "USB-DAC",
                fallbackDevice: speakers
            )
        )
        #expect(reconfiguredIndex != nil)
        #expect(fallbackIndex != nil)
        if let reconfiguredIndex, let fallbackIndex {
            #expect(reconfiguredIndex < fallbackIndex)
        }
        #expect(
            !recorded.contains(where: { event in
                if case .reconfigured(let reason, _) = event {
                    return reason != .outputDeviceDisconnected
                }
                return false
            })
        )
    }

    @Test("Explicit selection during disconnect debounce supersedes fallback notice and pins new device")
    func explicitSelectionDuringDisconnectDebounceSupersedesFallback() throws {
        let speakers = AudioOutputDevice(
            id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000, isDefault: true
        )
        let usbDAC = AudioOutputDevice(
            id: 20, uid: "USB-DAC", name: "USB DAC", sampleRate: 48_000, isDefault: false
        )
        let headphones = AudioOutputDevice(
            id: 30, uid: "Headphones", name: "Headphones", sampleRate: 48_000, isDefault: false
        )
        let backend = MockPassthroughBackend(
            outputDevice: speakers,
            availableDevices: [speakers, usbDAC, headphones]
        )
        let monitorFactory = MockSessionMonitorFactory()
        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            outputDeviceSelection: .device(uid: "USB-DAC"),
            reconfigurationDebounceInterval: 0.04,
            reconfigurationRetryDelay: 0
        )

        try engine.start(source: .systemAudio)

        let recovered = DispatchSemaphore(value: 0)
        let events = EventRecorder()
        engine.setEventHandler { event in
            events.record(event)
            if case .stateChanged(.running) = event {
                recovered.signal()
            }
        }

        backend.availableDevices = [speakers, headphones]
        monitorFactory.monitors[0].emit(.outputDeviceDisconnected(deviceID: 20))
        engine.setOutputDeviceSelection(.device(uid: "Headphones"))

        #expect(recovered.wait(timeout: .now() + 2.0) == .success)
        #expect(engine.outputDeviceSelection == .device(uid: "Headphones"))
        #expect(engine.state == .running(source: .systemAudio, outputDevice: headphones))
        #expect(monitorFactory.followDefaultFlags == [false, false])
        #expect(
            !events.snapshot.contains(where: { event in
                if case .outputDeviceFallbackToSystemDefault = event {
                    return true
                }
                return false
            })
        )
        #expect(
            events.contains(.reconfigured(reason: .outputDeviceSelectionChanged, outputDevice: headphones))
        )
    }

    @Test("Disconnect fallback notice survives transient retryable recovery errors")
    func disconnectFallbackNoticeSurvivesTransientRetry() throws {
        let speakers = AudioOutputDevice(
            id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000, isDefault: true
        )
        let usbDAC = AudioOutputDevice(
            id: 20, uid: "USB-DAC", name: "USB DAC", sampleRate: 48_000, isDefault: false
        )
        let backend = MockPassthroughBackend(outputDevice: speakers, availableDevices: [speakers, usbDAC])
        let monitorFactory = MockSessionMonitorFactory()
        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            outputDeviceSelection: .device(uid: "USB-DAC"),
            reconfigurationDebounceInterval: 0.02,
            reconfigurationRetryDelay: 0.01,
            maxReconfigurationRetries: 2
        )

        try engine.start(source: .systemAudio)

        let recovered = DispatchSemaphore(value: 0)
        let events = EventRecorder()
        engine.setEventHandler { event in
            events.record(event)
            if case .stateChanged(.running) = event {
                recovered.signal()
            }
        }

        backend.availableDevices = [speakers]
        backend.queuedErrors = [.noDefaultOutputDevice]
        monitorFactory.monitors[0].emit(.outputDeviceDisconnected(deviceID: 20))

        #expect(recovered.wait(timeout: .now() + 2.0) == .success)
        #expect(backend.startAttemptCount == 3)
        #expect(engine.outputDeviceSelection == .systemDefault)
        #expect(engine.state == .running(source: .systemAudio, outputDevice: speakers))
        #expect(monitorFactory.followDefaultFlags == [false, true])
        let recorded = events.snapshot
        let reconfiguredIndex = recorded.firstIndex(
            of: .reconfigured(reason: .outputDeviceDisconnected, outputDevice: speakers)
        )
        let fallbackIndex = recorded.firstIndex(
            of: .outputDeviceFallbackToSystemDefault(
                unavailableDeviceUID: "USB-DAC",
                fallbackDevice: speakers
            )
        )
        #expect(reconfiguredIndex != nil)
        #expect(fallbackIndex != nil)
        if let reconfiguredIndex, let fallbackIndex {
            #expect(reconfiguredIndex < fallbackIndex)
        }
    }

    @Test("stop during reconfiguration handoff cancels wait, tears down session, and invalidates tap before returning")
    func stopDuringReconfigurationHandoffWaitsForTeardownAndInvalidatesTap() throws {
        let speakers = AudioOutputDevice(
            id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000, isDefault: true
        )
        let headphones = AudioOutputDevice(
            id: 20, uid: "Headphones", name: "Headphones", sampleRate: 48_000, isDefault: false
        )
        let backend = MockPassthroughBackend(outputDevice: speakers, availableDevices: [speakers, headphones])
        let monitorFactory = MockSessionMonitorFactory()
        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0
        )

        let events = LockedBox<[String]>([])
        let handoffEntered = DispatchSemaphore(value: 0)
        let sawCancel = LockedBox(false)
        backend.onWaitUntilMutedHandoffSilent = { _, shouldCancel in
            handoffEntered.signal()
            let deadline = Date().addingTimeInterval(2.0)
            while Date() < deadline {
                if shouldCancel() {
                    sawCancel.value = true
                    break
                }
                Thread.sleep(forTimeInterval: 0.002)
            }
        }
        backend.onTeardownAndDetachReusableTap = {
            Thread.sleep(forTimeInterval: 0.03)
            events.withLock { $0.append("teardownCompleted") }
        }
        backend.onInvalidateTap = {
            Thread.sleep(forTimeInterval: 0.02)
            events.withLock { $0.append("invalidateCompleted") }
        }

        try engine.start(source: .systemAudio)
        backend.outputDevice = headphones
        monitorFactory.monitors[0].emit(.defaultOutputDeviceChanged)

        #expect(handoffEntered.wait(timeout: .now() + 2.0) == .success)
        engine.stop()
        events.withLock { $0.append("stopReturned") }

        #expect(sawCancel.value)
        #expect(engine.state == .stopped)
        #expect(backend.createdSessions.count == 1)
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(backend.createdSessions[0].detachedTap?.invalidateCount == 1)
        #expect(backend.maxConcurrentActiveSessions == 1)
        #expect(events.value == ["teardownCompleted", "invalidateCompleted", "stopReturned"])
    }

    @Test("start during reconfiguration handoff waits for old session teardown before starting new session")
    func startDuringReconfigurationHandoffWaitsForOldTeardownBeforeStartingNewSession() throws {
        let speakers = AudioOutputDevice(
            id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000, isDefault: true
        )
        let headphones = AudioOutputDevice(
            id: 20, uid: "Headphones", name: "Headphones", sampleRate: 48_000, isDefault: false
        )
        let backend = MockPassthroughBackend(outputDevice: speakers, availableDevices: [speakers, headphones])
        let monitorFactory = MockSessionMonitorFactory()
        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0
        )

        let events = LockedBox<[String]>([])
        let handoffEntered = DispatchSemaphore(value: 0)
        backend.onWaitUntilMutedHandoffSilent = { _, shouldCancel in
            handoffEntered.signal()
            let deadline = Date().addingTimeInterval(2.0)
            while Date() < deadline && !shouldCancel() {
                Thread.sleep(forTimeInterval: 0.002)
            }
        }
        backend.onTeardownAndDetachReusableTap = {
            Thread.sleep(forTimeInterval: 0.03)
            events.withLock { $0.append("oldTeardownCompleted") }
        }
        backend.onInvalidateTap = {
            Thread.sleep(forTimeInterval: 0.02)
            events.withLock { $0.append("oldTapInvalidated") }
        }
        backend.onStartSession = { attempt in
            if attempt >= 2 {
                events.withLock { $0.append("newStartSession(\(attempt))") }
            }
        }

        try engine.start(source: .systemAudio)
        backend.outputDevice = headphones
        monitorFactory.monitors[0].emit(.defaultOutputDeviceChanged)

        #expect(handoffEntered.wait(timeout: .now() + 2.0) == .success)
        try engine.start(source: .systemAudio)

        #expect(engine.state == .running(source: .systemAudio, outputDevice: headphones))
        #expect(backend.createdSessions.count == 2)
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(backend.createdSessions[0].detachedTap?.invalidateCount == 1)
        #expect(backend.createdSessions[1].teardownCount == 0)
        #expect(backend.maxConcurrentActiveSessions == 1)
        #expect(
            events.value == ["oldTeardownCompleted", "oldTapInvalidated", "newStartSession(2)"]
        )
    }

    @Test("stop and start during worker startSession wait for cancelled session teardown")
    func stopAndStartDuringReconfigurationBackendStartSessionWaitForCancelledSessionTeardown() throws {
        // Subcase A: stop() waits for the cancelled replacement session created by the worker to finish teardown.
        do {
            let speakers = AudioOutputDevice(
                id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000, isDefault: true
            )
            let headphones = AudioOutputDevice(
                id: 20, uid: "Headphones", name: "Headphones", sampleRate: 48_000, isDefault: false
            )
            let backend = MockPassthroughBackend(outputDevice: speakers, availableDevices: [speakers, headphones])
            let monitorFactory = MockSessionMonitorFactory()
            let engine = ProcessTapAudioEngine(
                backend: backend,
                monitorFactory: monitorFactory,
                reconfigurationDebounceInterval: 0,
                reconfigurationRetryDelay: 0
            )

            let events = LockedBox<[String]>([])
            let workerStartEntered = DispatchSemaphore(value: 0)
            let allowWorkerStartFinish = DispatchSemaphore(value: 0)
            let stopStarted = DispatchSemaphore(value: 0)
            let stopFinished = DispatchSemaphore(value: 0)
            let threads = ManagedTestThreadGroup()
            defer { threads.waitAllOrFail() }

            backend.onStartSession = { attempt in
                if attempt == 2 {
                    workerStartEntered.signal()
                    _ = allowWorkerStartFinish.wait(timeout: .now() + 2.0)
                }
            }
            backend.onTeardown = {
                Thread.sleep(forTimeInterval: 0.03)
                events.withLock { $0.append("cancelledTeardownCompleted") }
            }

            try engine.start(source: .systemAudio)
            backend.outputDevice = headphones
            monitorFactory.monitors[0].emit(.defaultOutputDeviceChanged)
            #expect(workerStartEntered.wait(timeout: .now() + 2.0) == .success)

            threads.spawn(
                onComplete: { stopFinished.signal() },
                body: {
                    stopStarted.signal()
                    engine.stop()
                    events.withLock { $0.append("stopReturned") }
                }
            )

            #expect(stopStarted.wait(timeout: .now() + 2.0) == .success)
            #expect(stopFinished.wait(timeout: .now() + 0.05) == .timedOut)

            allowWorkerStartFinish.signal()
            #expect(stopFinished.wait(timeout: .now() + 2.0) == .success)
            #expect(threads.waitAll())

            #expect(engine.state == .stopped)
            #expect(backend.createdSessions.count == 2)
            #expect(backend.createdSessions[0].teardownCount == 1)
            #expect(backend.createdSessions[1].teardownCount == 1)
            #expect(backend.maxConcurrentActiveSessions == 1)
            #expect(events.value == ["cancelledTeardownCompleted", "stopReturned"])
        }

        // Subcase B: start(source:) waits for the cancelled replacement session teardown before starting session 3.
        do {
            let speakers = AudioOutputDevice(
                id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000, isDefault: true
            )
            let headphones = AudioOutputDevice(
                id: 20, uid: "Headphones", name: "Headphones", sampleRate: 48_000, isDefault: false
            )
            let backend = MockPassthroughBackend(outputDevice: speakers, availableDevices: [speakers, headphones])
            let monitorFactory = MockSessionMonitorFactory()
            let engine = ProcessTapAudioEngine(
                backend: backend,
                monitorFactory: monitorFactory,
                reconfigurationDebounceInterval: 0,
                reconfigurationRetryDelay: 0
            )

            let events = LockedBox<[String]>([])
            let workerStartEntered = DispatchSemaphore(value: 0)
            let allowWorkerStartFinish = DispatchSemaphore(value: 0)
            let startStarted = DispatchSemaphore(value: 0)
            let startFinished = DispatchSemaphore(value: 0)
            let startError = LockedBox<(any Error)?>(nil)
            let threads = ManagedTestThreadGroup()
            defer { threads.waitAllOrFail() }

            backend.onStartSession = { attempt in
                if attempt == 2 {
                    workerStartEntered.signal()
                    _ = allowWorkerStartFinish.wait(timeout: .now() + 2.0)
                } else if attempt == 3 {
                    events.withLock { $0.append("callerStartSession") }
                }
            }
            backend.onTeardown = {
                Thread.sleep(forTimeInterval: 0.03)
                events.withLock { $0.append("cancelledTeardownCompleted") }
            }

            try engine.start(source: .systemAudio)
            backend.outputDevice = headphones
            monitorFactory.monitors[0].emit(.defaultOutputDeviceChanged)
            #expect(workerStartEntered.wait(timeout: .now() + 2.0) == .success)

            threads.spawn(
                onComplete: { startFinished.signal() },
                body: {
                    startStarted.signal()
                    do {
                        _ = try engine.start(source: .systemAudio)
                    } catch {
                        startError.value = error
                    }
                }
            )

            #expect(startStarted.wait(timeout: .now() + 2.0) == .success)
            #expect(startFinished.wait(timeout: .now() + 0.05) == .timedOut)

            allowWorkerStartFinish.signal()
            #expect(startFinished.wait(timeout: .now() + 2.0) == .success)
            #expect(threads.waitAll())

            #expect(startError.value == nil)
            #expect(engine.state == .running(source: .systemAudio, outputDevice: headphones))
            #expect(backend.createdSessions.count == 3)
            #expect(backend.createdSessions[0].teardownCount == 1)
            #expect(backend.createdSessions[1].teardownCount == 1)
            #expect(backend.createdSessions[2].teardownCount == 0)
            #expect(backend.maxConcurrentActiveSessions == 1)
            #expect(events.value == ["cancelledTeardownCompleted", "callerStartSession"])
        }
    }

    @Test("stop during immediate disconnect teardown waits for teardown and tap invalidation")
    func stopDuringImmediateDisconnectTeardownWaitsForCompletion() throws {
        let usbDAC = AudioOutputDevice(
            id: 20, uid: "USB-DAC", name: "USB DAC", sampleRate: 48_000, isDefault: true
        )
        let speakers = AudioOutputDevice(
            id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000, isDefault: false
        )
        let backend = MockPassthroughBackend(outputDevice: usbDAC, availableDevices: [usbDAC, speakers])
        let monitorFactory = MockSessionMonitorFactory()
        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0.05,
            reconfigurationRetryDelay: 0
        )

        let events = LockedBox<[String]>([])
        let teardownEntered = DispatchSemaphore(value: 0)
        let allowTeardownFinish = DispatchSemaphore(value: 0)
        let disconnectFinished = DispatchSemaphore(value: 0)
        let stopStarted = DispatchSemaphore(value: 0)
        let stopFinished = DispatchSemaphore(value: 0)
        let threads = ManagedTestThreadGroup()
        defer { threads.waitAllOrFail() }

        backend.onTeardownAndDetachReusableTap = {
            teardownEntered.signal()
            _ = allowTeardownFinish.wait(timeout: .now() + 2.0)
            events.withLock { $0.append("disconnectTeardownCompleted") }
        }
        backend.onInvalidateTap = {
            Thread.sleep(forTimeInterval: 0.02)
            events.withLock { $0.append("disconnectTapInvalidated") }
        }

        try engine.start(source: .systemAudio)
        backend.outputDevice = speakers
        threads.spawn(
            onComplete: { disconnectFinished.signal() },
            body: {
                monitorFactory.monitors[0].emit(.outputDeviceDisconnected(deviceID: 20))
            }
        )

        #expect(teardownEntered.wait(timeout: .now() + 2.0) == .success)

        threads.spawn(
            onComplete: { stopFinished.signal() },
            body: {
                stopStarted.signal()
                engine.stop()
                events.withLock { $0.append("stopReturned") }
            }
        )

        #expect(stopStarted.wait(timeout: .now() + 2.0) == .success)
        #expect(stopFinished.wait(timeout: .now() + 0.05) == .timedOut)

        allowTeardownFinish.signal()
        #expect(stopFinished.wait(timeout: .now() + 2.0) == .success)
        #expect(disconnectFinished.wait(timeout: .now() + 2.0) == .success)
        #expect(threads.waitAll())

        #expect(engine.state == .stopped)
        #expect(backend.createdSessions.count == 1)
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(backend.createdSessions[0].detachedTap?.invalidateCount == 1)
        #expect(events.value == ["disconnectTeardownCompleted", "disconnectTapInvalidated", "stopReturned"])
    }

    @Test("Calling stop reentrantly from eventHandler does not deadlock")
    func reentrantStopFromEventHandlerDoesNotDeadlock() throws {
        let speakers = AudioOutputDevice(
            id: 10, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000, isDefault: true
        )
        let backend = MockPassthroughBackend(outputDevice: speakers)
        let engine = ProcessTapAudioEngine(backend: backend)

        let didTriggerReentrantStop = LockedBox(false)
        engine.setEventHandler { event in
            if case .stateChanged(.running) = event {
                let shouldStop = !didTriggerReentrantStop.value
                if shouldStop {
                    didTriggerReentrantStop.value = true
                    engine.stop()
                }
            }
        }

        let startFinished = DispatchSemaphore(value: 0)
        let startError = LockedBox<(any Error)?>(nil)
        let threads = ManagedTestThreadGroup()
        defer { threads.waitAllOrFail() }
        threads.spawn(
            onComplete: { startFinished.signal() },
            body: {
                do {
                    _ = try engine.start(source: .systemAudio)
                } catch {
                    startError.value = error
                }
            }
        )

        #expect(startFinished.wait(timeout: .now() + 2.0) == .success)
        #expect(threads.waitAll())
        #expect(startError.value == nil)
        #expect(didTriggerReentrantStop.value)
        #expect(engine.state == .stopped)
        let sessions = backend.createdSessions
        #expect(sessions.count == 1)
        #expect(sessions.first?.teardownCount == 1)
    }
}

// MARK: - Mocks

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        self.storage = value
    }

    var value: Value {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            storage = newValue
        }
    }

    func withLock(_ body: (inout Value) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&storage)
    }
}

private final class EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [AudioEngineEvent] = []

    func record(_ event: AudioEngineEvent) {
        lock.lock()
        recorded.append(event)
        lock.unlock()
    }

    var snapshot: [AudioEngineEvent] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func contains(_ event: AudioEngineEvent) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return recorded.contains(event)
    }
}

private final class MockSessionMonitor: AudioSessionMonitoring, @unchecked Sendable {
    private let onEvent: @Sendable (AudioSessionMonitorEvent) -> Void
    private let lock = NSLock()
    private var _stopCount = 0

    var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _stopCount
    }

    init(onEvent: @escaping @Sendable (AudioSessionMonitorEvent) -> Void) {
        self.onEvent = onEvent
    }

    func emit(_ event: AudioSessionMonitorEvent) {
        onEvent(event)
    }

    func stop() {
        lock.lock()
        _stopCount += 1
        lock.unlock()
    }
}

private final class MockSessionMonitorFactory: AudioSessionMonitorFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var _monitors: [MockSessionMonitor] = []
    private var _followDefaultFlags: [Bool] = []

    var monitors: [MockSessionMonitor] {
        lock.lock()
        defer { lock.unlock() }
        return _monitors
    }

    var followDefaultFlags: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return _followDefaultFlags
    }

    func startMonitoring(
        source: AudioCaptureSource,
        outputDevice: AudioOutputDevice,
        onEvent: @escaping @Sendable (AudioSessionMonitorEvent) -> Void
    ) -> any AudioSessionMonitoring {
        startMonitoring(
            source: source,
            outputDevice: outputDevice,
            followDefaultOutputDevice: true,
            onEvent: onEvent
        )
    }

    func startMonitoring(
        source: AudioCaptureSource,
        outputDevice: AudioOutputDevice,
        followDefaultOutputDevice: Bool,
        onEvent: @escaping @Sendable (AudioSessionMonitorEvent) -> Void
    ) -> any AudioSessionMonitoring {
        let monitor = MockSessionMonitor(onEvent: onEvent)
        lock.lock()
        _monitors.append(monitor)
        _followDefaultFlags.append(followDefaultOutputDevice)
        lock.unlock()
        return monitor
    }
}

private final class MockReusableProcessTap: ReusableProcessTap, @unchecked Sendable {
    private let lock = NSLock()
    private var _invalidateCount = 0
    private let onLifecycleEvent: (@Sendable (String) -> Void)?
    private let onInvalidateTap: (@Sendable () -> Void)?

    var invalidateCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _invalidateCount
    }

    init(
        onLifecycleEvent: (@Sendable (String) -> Void)? = nil,
        onInvalidateTap: (@Sendable () -> Void)? = nil
    ) {
        self.onLifecycleEvent = onLifecycleEvent
        self.onInvalidateTap = onInvalidateTap
    }

    func invalidate() {
        lock.lock()
        _invalidateCount += 1
        let callback = onLifecycleEvent
        let invalidateHook = onInvalidateTap
        lock.unlock()
        invalidateHook?()
        callback?("invalidateTap")
    }
}

private final class MockPassthroughSession: AudioPassthroughSession, @unchecked Sendable {
    let outputDeviceResolution: AudioOutputDeviceResolution
    var outputDevice: AudioOutputDevice { outputDeviceResolution.device }
    private let pitchControlStore: PitchShiftControlStore
    private let supportsInPlaceDSPUpdate: Bool
    private let lock = NSLock()
    private var _dspConfiguration: DSPConfiguration
    private var _teardownCount = 0
    private var _beginMutedHandoffCount = 0
    private var _inPlaceDSPUpdateCount = 0
    private var _didMarkInactive = false
    private var _detachedTap: MockReusableProcessTap?
    private var _nextDSPUpdateError: (any Error)?
    private let onLifecycleEvent: (@Sendable (String) -> Void)?
    private let onWaitUntilMutedHandoffSilent: (@Sendable (TimeInterval, @Sendable () -> Bool) -> Void)?
    private let onTeardownAndDetachReusableTap: (@Sendable () -> Void)?
    private let onTeardown: (@Sendable () -> Void)?
    private let onInvalidateTap: (@Sendable () -> Void)?
    private let onMarkInactive: (@Sendable () -> Void)?

    var teardownCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _teardownCount
    }

    var beginMutedHandoffCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _beginMutedHandoffCount
    }

    var inPlaceDSPUpdateCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _inPlaceDSPUpdateCount
    }

    var detachedTap: MockReusableProcessTap? {
        lock.lock()
        defer { lock.unlock() }
        return _detachedTap
    }

    var nextDSPUpdateError: (any Error)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _nextDSPUpdateError
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _nextDSPUpdateError = newValue
        }
    }

    var latencyMetrics: LiveCaptureLatencyMetrics? {
        lock.lock()
        let config = _dspConfiguration
        lock.unlock()
        let rate = outputDevice.sampleRate > 0 ? outputDevice.sampleRate : 48_000.0
        let snapshot = pitchControlStore.load()
        return LiveCaptureLatencyMetrics(
            dspLatencySeconds: config.latencySeconds(at: rate),
            audioIOBufferLatencySeconds: 1096.0 / rate,
            outputDeviceLatencySeconds: 494.0 / rate,
            sampleRate: rate,
            fftSize: config.fftSize,
            ioBufferFrameSize: 512,
            isMeasured: true,
            pitchShiftLatencySeconds: 4096.0 / rate,
            isPitchShiftActive: !snapshot.isBypassed
        )
    }

    var pitchShiftLatencyInfo: LivePitchShiftLatencyInfo? {
        let rate = outputDevice.sampleRate > 0 ? outputDevice.sampleRate : 48_000.0
        let snapshot = pitchControlStore.load()
        return LivePitchShiftLatencyInfo(
            isActive: !snapshot.isBypassed,
            configuredLatencySeconds: 4096.0 / rate
        )
    }

    init(
        outputDeviceResolution: AudioOutputDeviceResolution,
        dspConfiguration: DSPConfiguration = .standard,
        pitchControlStore: PitchShiftControlStore = PitchShiftControlStore(),
        supportsInPlaceDSPUpdate: Bool = true,
        onLifecycleEvent: (@Sendable (String) -> Void)? = nil,
        onWaitUntilMutedHandoffSilent: (@Sendable (TimeInterval, @Sendable () -> Bool) -> Void)? = nil,
        onTeardownAndDetachReusableTap: (@Sendable () -> Void)? = nil,
        onTeardown: (@Sendable () -> Void)? = nil,
        onInvalidateTap: (@Sendable () -> Void)? = nil,
        onMarkInactive: (@Sendable () -> Void)? = nil
    ) {
        self.outputDeviceResolution = outputDeviceResolution
        self._dspConfiguration = dspConfiguration
        self.pitchControlStore = pitchControlStore
        self.supportsInPlaceDSPUpdate = supportsInPlaceDSPUpdate
        self.onLifecycleEvent = onLifecycleEvent
        self.onWaitUntilMutedHandoffSilent = onWaitUntilMutedHandoffSilent
        self.onTeardownAndDetachReusableTap = onTeardownAndDetachReusableTap
        self.onTeardown = onTeardown
        self.onInvalidateTap = onInvalidateTap
        self.onMarkInactive = onMarkInactive
    }

    func updateDSPConfiguration(_ configuration: DSPConfiguration) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard supportsInPlaceDSPUpdate, _teardownCount == 0 else {
            return false
        }
        if let error = _nextDSPUpdateError {
            _nextDSPUpdateError = nil
            throw error
        }
        _dspConfiguration = configuration
        _inPlaceDSPUpdateCount += 1
        return true
    }

    func beginMutedHandoff() {
        lock.lock()
        _beginMutedHandoffCount += 1
        let callback = onLifecycleEvent
        lock.unlock()
        callback?("beginMutedHandoff")
    }

    func waitUntilMutedHandoffSilent(timeout: TimeInterval, shouldCancel: @Sendable () -> Bool) {
        lock.lock()
        let callback = onLifecycleEvent
        let waitHook = onWaitUntilMutedHandoffSilent
        lock.unlock()
        waitHook?(timeout, shouldCancel)
        callback?("waitUntilMutedHandoffSilent")
    }

    func teardownAndDetachReusableTap() -> (any ReusableProcessTap)? {
        lock.lock()
        _teardownCount += 1
        let shouldMarkInactive = !_didMarkInactive
        _didMarkInactive = true
        let tap = MockReusableProcessTap(
            onLifecycleEvent: onLifecycleEvent,
            onInvalidateTap: onInvalidateTap
        )
        _detachedTap = tap
        let callback = onLifecycleEvent
        let detachHook = onTeardownAndDetachReusableTap
        let markInactiveHook = shouldMarkInactive ? onMarkInactive : nil
        lock.unlock()
        detachHook?()
        markInactiveHook?()
        callback?("teardownAndDetachReusableTap")
        return tap
    }

    func teardown() {
        lock.lock()
        _teardownCount += 1
        let shouldMarkInactive = !_didMarkInactive
        _didMarkInactive = true
        let callback = onLifecycleEvent
        let teardownHook = onTeardown
        let markInactiveHook = shouldMarkInactive ? onMarkInactive : nil
        lock.unlock()
        teardownHook?()
        markInactiveHook?()
        callback?("teardown")
    }
}

private final class MockPassthroughBackend: AudioPassthroughBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _outputDevice: AudioOutputDevice
    private var _availableDevices: [AudioOutputDevice]
    private var _dspConfiguration: DSPConfiguration = .standard
    private let pitchControlStore = PitchShiftControlStore()
    private var _createdSessions: [MockPassthroughSession] = []
    private var _recordedSelections: [AudioOutputDeviceSelection] = []
    private var _receivedReusedTaps: [MockReusableProcessTap?] = []
    private var _nextError: (any Error)?
    private var _queuedErrors: [AudioCaptureError] = []
    private var _invalidatesReusedTapOnQueuedError = false
    private var _startAttemptCount = 0
    private var _activeSessionCount = 0
    private var _maxConcurrentActiveSessions = 0
    private var _supportsInPlaceDSPUpdate = true
    private var _onLifecycleEvent: (@Sendable (String) -> Void)?
    private var _onStartSession: (@Sendable (Int) -> Void)?
    private var _onWaitUntilMutedHandoffSilent: (@Sendable (TimeInterval, @Sendable () -> Bool) -> Void)?
    private var _onTeardownAndDetachReusableTap: (@Sendable () -> Void)?
    private var _onTeardown: (@Sendable () -> Void)?
    private var _onInvalidateTap: (@Sendable () -> Void)?

    var onLifecycleEvent: (@Sendable (String) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onLifecycleEvent
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _onLifecycleEvent = newValue
        }
    }

    var onStartSession: (@Sendable (Int) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onStartSession
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _onStartSession = newValue
        }
    }

    var onWaitUntilMutedHandoffSilent: (@Sendable (TimeInterval, @Sendable () -> Bool) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onWaitUntilMutedHandoffSilent
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _onWaitUntilMutedHandoffSilent = newValue
        }
    }

    var onTeardownAndDetachReusableTap: (@Sendable () -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onTeardownAndDetachReusableTap
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _onTeardownAndDetachReusableTap = newValue
        }
    }

    var onTeardown: (@Sendable () -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onTeardown
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _onTeardown = newValue
        }
    }

    var onInvalidateTap: (@Sendable () -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onInvalidateTap
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _onInvalidateTap = newValue
        }
    }

    var maxConcurrentActiveSessions: Int {
        lock.lock()
        defer { lock.unlock() }
        return _maxConcurrentActiveSessions
    }

    var supportsInPlaceDSPUpdate: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _supportsInPlaceDSPUpdate
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _supportsInPlaceDSPUpdate = newValue
        }
    }

    var dspConfiguration: DSPConfiguration {
        lock.lock()
        defer { lock.unlock() }
        return _dspConfiguration
    }

    var isPitchTransposeEnabled: Bool {
        !pitchControlStore.isBypassed
    }

    var pitchTranspose: PitchTranspose {
        pitchControlStore.transpose
    }

    func updateDSPConfiguration(_ configuration: DSPConfiguration) {
        lock.lock()
        _dspConfiguration = configuration
        lock.unlock()
    }

    func setPitchTransposeEnabled(_ isEnabled: Bool) {
        pitchControlStore.setBypassed(!isEnabled)
    }

    func setPitchTranspose(_ transpose: PitchTranspose) {
        pitchControlStore.store(transpose)
    }

    var outputDevice: AudioOutputDevice {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _outputDevice
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _outputDevice = newValue
        }
    }

    var availableDevices: [AudioOutputDevice] {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _availableDevices
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _availableDevices = newValue
        }
    }

    var createdSessions: [MockPassthroughSession] {
        lock.lock()
        defer { lock.unlock() }
        return _createdSessions
    }

    var recordedSelections: [AudioOutputDeviceSelection] {
        lock.lock()
        defer { lock.unlock() }
        return _recordedSelections
    }

    var receivedReusedTaps: [MockReusableProcessTap?] {
        lock.lock()
        defer { lock.unlock() }
        return _receivedReusedTaps
    }

    var startAttemptCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _startAttemptCount
    }

    var nextError: (any Error)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _nextError
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _nextError = newValue
        }
    }

    var queuedErrors: [AudioCaptureError] {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _queuedErrors
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _queuedErrors = newValue
        }
    }

    var invalidatesReusedTapOnQueuedError: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _invalidatesReusedTapOnQueuedError
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _invalidatesReusedTapOnQueuedError = newValue
        }
    }

    init(outputDevice: AudioOutputDevice, availableDevices: [AudioOutputDevice] = []) {
        self._outputDevice = outputDevice
        self._availableDevices = availableDevices
    }

    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
        try startSession(for: source, outputDeviceSelection: .systemDefault, reusingTap: nil)
    }

    func startSession(
        for source: AudioCaptureSource,
        outputDeviceSelection: AudioOutputDeviceSelection
    ) throws -> any AudioPassthroughSession {
        try startSession(for: source, outputDeviceSelection: outputDeviceSelection, reusingTap: nil)
    }

    func startSession(
        for source: AudioCaptureSource,
        outputDeviceSelection: AudioOutputDeviceSelection,
        reusingTap reusableTap: (any ReusableProcessTap)?
    ) throws -> any AudioPassthroughSession {
        lock.lock()
        _startAttemptCount += 1
        let attempt = _startAttemptCount
        _recordedSelections.append(outputDeviceSelection)
        _receivedReusedTaps.append(reusableTap as? MockReusableProcessTap)
        let lifecycle = _onLifecycleEvent
        let startHook = _onStartSession
        let waitHook = _onWaitUntilMutedHandoffSilent
        let detachHook = _onTeardownAndDetachReusableTap
        let teardownHook = _onTeardown
        let invalidateHook = _onInvalidateTap
        let shouldThrowQueued = !_queuedErrors.isEmpty
        let queuedError = shouldThrowQueued ? _queuedErrors.removeFirst() : nil
        let shouldInvalidateOnQueued = _invalidatesReusedTapOnQueuedError
        let nextErr = _nextError
        if nextErr != nil && !shouldThrowQueued {
            _nextError = nil
        }
        let resolution: AudioOutputDeviceResolution
        switch outputDeviceSelection {
        case .systemDefault:
            resolution = AudioOutputDeviceResolution(device: _outputDevice)
        case .device(let uid):
            let trimmed = uid.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, let matched = _availableDevices.first(where: { $0.uid == trimmed }) {
                resolution = AudioOutputDeviceResolution(device: matched)
            } else {
                resolution = AudioOutputDeviceResolution(
                    device: _outputDevice,
                    didFallbackToSystemDefault: true,
                    unavailableDeviceUID: trimmed.isEmpty ? nil : trimmed
                )
            }
        }
        let config = _dspConfiguration
        let supportsInPlace = _supportsInPlaceDSPUpdate
        let willFail = queuedError != nil || nextErr != nil
        if !willFail {
            _activeSessionCount += 1
            if _activeSessionCount > _maxConcurrentActiveSessions {
                _maxConcurrentActiveSessions = _activeSessionCount
            }
        }
        lock.unlock()

        lifecycle?(reusableTap != nil ? "startSession(reusedTap)" : "startSession")
        startHook?(attempt)
        if let queuedError {
            if shouldInvalidateOnQueued {
                reusableTap?.invalidate()
            }
            throw queuedError
        }
        if let nextErr {
            throw nextErr
        }
        let session = MockPassthroughSession(
            outputDeviceResolution: resolution,
            dspConfiguration: config,
            pitchControlStore: pitchControlStore,
            supportsInPlaceDSPUpdate: supportsInPlace,
            onLifecycleEvent: lifecycle,
            onWaitUntilMutedHandoffSilent: waitHook,
            onTeardownAndDetachReusableTap: detachHook,
            onTeardown: teardownHook,
            onInvalidateTap: invalidateHook,
            onMarkInactive: { [weak self] in
                guard let self else {
                    return
                }
                self.lock.lock()
                self._activeSessionCount = max(0, self._activeSessionCount - 1)
                self.lock.unlock()
            }
        )
        lock.lock()
        _createdSessions.append(session)
        lock.unlock()
        return session
    }
}
