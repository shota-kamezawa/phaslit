import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import Testing

@testable import PhaslitInputMonitor

@Suite("InputMonitorAudioEngine Tests")
struct InputMonitorAudioEngineTests {
    @Test("Starts with default input device, tracks running state, and tears down cleanly on stop")
    func startAndStopLifecycle() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)

        let backend = MockInputMonitorBackend(outputDevice: speakers)
        let permission = MockMicrophonePermissionChecker(status: .authorized)
        let catalog = MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar)
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: permission,
            deviceCatalog: catalog
        )

        #expect(engine.state == .stopped)
        #expect(!engine.state.isRunning)
        #expect(!engine.state.isActive)
        #expect(engine.bufferSize == .default)
        #expect(engine.actualBufferFrameSize == nil)
        #expect(!engine.isUsingAggregateDevice)
        #expect(engine.levelSnapshot == .silent)
        #expect(engine.latencyMetrics == nil)
        #expect(engine.microphonePermissionStatus() == .authorized)
        #expect(engine.microphoneSettingsURL?.scheme == "x-apple.systempreferences")
        #expect(try engine.availableInputDevices() == [guitar])
        #expect(try engine.defaultInputDevice() == guitar)

        let output = try engine.start()
        #expect(output == speakers)
        #expect(engine.state == .running(inputDevice: guitar, outputDevice: speakers, bufferSize: .frames128))
        #expect(engine.state.isRunning)
        #expect(engine.state.activeInputDevice == guitar)
        #expect(engine.state.activeOutputDevice == speakers)
        #expect(engine.state.activeBufferSize == .frames128)
        #expect(engine.actualBufferFrameSize == 128)
        #expect(engine.isUsingAggregateDevice)
        #expect(backend.createdSessions.count == 1)
        #expect(backend.createdSessions[0].teardownCount == 0)

        engine.stop()
        #expect(engine.state == .stopped)
        #expect(engine.actualBufferFrameSize == nil)
        #expect(!engine.isUsingAggregateDevice)
        #expect(engine.levelSnapshot == .silent)
        #expect(engine.latencyMetrics == nil)
        #expect(backend.createdSessions[0].teardownCount == 1)

        // Repeated stop is safely idempotent.
        engine.stop()
        #expect(backend.createdSessions[0].teardownCount == 1)
    }

    @Test("Rejects start when microphone permission is not authorized and supports async permission request")
    func microphonePermissionEnforcementAndRequestFlow() async throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)
        let backend = MockInputMonitorBackend(outputDevice: speakers)
        let catalog = MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar)

        for unauthorizedStatus in [
            MicrophonePermissionStatus.notDetermined,
            MicrophonePermissionStatus.denied,
            MicrophonePermissionStatus.restricted,
        ] {
            let permission = MockMicrophonePermissionChecker(status: unauthorizedStatus)
            let engine = InputMonitorAudioEngine(
                backend: backend,
                permissionChecker: permission,
                deviceCatalog: catalog
            )
            #expect(throws: InputMonitorError.microphonePermissionDenied(status: unauthorizedStatus)) {
                try engine.start()
            }
            #expect(throws: InputMonitorError.microphonePermissionDenied(status: unauthorizedStatus)) {
                try engine.start(inputDeviceUID: guitar.uid)
            }
            #expect(engine.state == .stopped)
        }
        #expect(backend.createdSessions.isEmpty)

        // Requesting permission transitions .notDetermined -> .authorized and allows start.
        let permission = MockMicrophonePermissionChecker(
            status: .notDetermined,
            requestResult: .authorized
        )
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: permission,
            deviceCatalog: catalog
        )
        let granted = await engine.requestMicrophonePermission()
        #expect(granted == .authorized)
        #expect(permission.requestAccessCallCount == 1)

        _ = try engine.start()
        #expect(engine.state.isRunning)
        #expect(backend.createdSessions.count == 1)

        // Revoking permission tears down the active session when start is attempted again.
        permission.status = .denied
        #expect(throws: InputMonitorError.microphonePermissionDenied(status: .denied)) {
            try engine.start(inputDevice: guitar)
        }
        #expect(engine.state == .stopped)
        #expect(backend.createdSessions[0].teardownCount == 1)
    }

    @Test("Resolves devices by UID, switches input devices cleanly, and handles catalog or backend failures")
    func inputDeviceResolutionSwitchingAndErrors() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let usbMic = Self.makeInputDevice(
            id: 11,
            uid: "USB-Mic",
            name: "USB Condenser Mic",
            channels: 1,
            isDefault: false
        )
        // Same UID/ID as guitar -> single full-duplex device topology.
        let scarlettOutput = AudioOutputDevice(
            id: 10,
            uid: "Scarlett-2i2",
            name: "Scarlett 2i2",
            sampleRate: 48_000
        )

        let backend = MockInputMonitorBackend(outputDevice: scarlettOutput)
        let permission = MockMicrophonePermissionChecker(status: .authorized)
        let catalog = MockInputDeviceCatalog(devices: [guitar, usbMic], defaultDevice: nil)
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: permission,
            deviceCatalog: catalog
        )

        // Missing default input device throws .noDefaultInputDevice.
        #expect(throws: InputMonitorError.noDefaultInputDevice) {
            try engine.start()
        }

        // Unknown UID throws .inputDeviceUnavailable.
        #expect(throws: InputMonitorError.inputDeviceUnavailable(name: "missing-uid")) {
            try engine.start(inputDeviceUID: "missing-uid")
        }

        // Start by valid UID (single-device topology when input UID == output UID).
        _ = try engine.start(inputDeviceUID: guitar.uid)
        #expect(backend.createdSessions.count == 1)
        #expect(!engine.isUsingAggregateDevice)

        // Switching to the exact same running device is a glitch-free no-op.
        let sameOutput = try engine.switchInputDevice(to: guitar)
        #expect(sameOutput == scarlettOutput)
        #expect(backend.createdSessions.count == 1)
        #expect(backend.createdSessions[0].teardownCount == 0)

        // Switching to a different device tears down the previous session first and switches to aggregate topology.
        _ = try engine.switchInputDevice(to: usbMic)
        #expect(backend.createdSessions.count == 2)
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(backend.createdSessions[1].teardownCount == 0)
        #expect(engine.state.activeInputDevice == usbMic)
        #expect(engine.isUsingAggregateDevice)

        // Backend start failure tears down prior session and resets state to .stopped.
        backend.nextError = InputMonitorError.ioStartFailed(status: -50)
        #expect(throws: InputMonitorError.ioStartFailed(status: -50)) {
            try engine.switchInputDevice(to: guitar)
        }
        #expect(backend.createdSessions[1].teardownCount == 1)
        #expect(engine.state == .stopped)

        // Catalog errors are wrapped into InputMonitorError.
        catalog.nextError = AudioCaptureError.devicePropertyUnavailable(
            property: "kAudioHardwarePropertyDevices",
            status: -1
        )
        #expect(
            throws: InputMonitorError.devicePropertyUnavailable(
                property: "kAudioHardwarePropertyDevices",
                status: -1
            )
        ) {
            _ = try engine.availableInputDevices()
        }
    }

    @Test("Updates gain, channel routing, and mute lock-free without restarting the active session")
    func realtimeParameterUpdatesWithoutRestart() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)

        let backend = MockInputMonitorBackend(outputDevice: speakers)
        let permission = MockMicrophonePermissionChecker(status: .authorized)
        let catalog = MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar)
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: permission,
            deviceCatalog: catalog
        )

        _ = try engine.start(inputDevice: guitar)
        #expect(backend.createdSessions.count == 1)
        let sessionStore = try #require(backend.lastControlStore)
        #expect(sessionStore === engine.controlStore)

        // Immediate gain, routing, and mute changes reflect lock-free without tearing down the session.
        engine.setGain(1.5)
        engine.setChannelRouting(.ch2Mono)
        engine.setMuted(true)

        let realtime1 = try #require(sessionStore.tryLoadRealtime())
        #expect(realtime1.gain == 1.5)
        #expect(realtime1.channelRouting == .ch2Mono)
        #expect(realtime1.isMuted)
        #expect(realtime1.effectiveGain == 0.0)
        #expect(engine.parameters == realtime1)
        #expect(backend.createdSessions.count == 1)
        #expect(backend.createdSessions[0].teardownCount == 0)

        // Full parameter replacement also propagates lock-free and clamps out-of-range gain.
        engine.updateParameters(
            InputMonitorParameters(gain: 99.0, channelRouting: .ch1And2Stereo, isMuted: false)
        )
        let realtime2 = try #require(sessionStore.tryLoadRealtime())
        #expect(realtime2.gain == InputMonitorParameters.gainRange.upperBound)
        #expect(realtime2.channelRouting == .ch1And2Stereo)
        #expect(!realtime2.isMuted)
        #expect(backend.createdSessions.count == 1)
    }

    @Test("Switches buffer sizes cleanly, updates latency metrics, and rolls back on failure")
    func bufferSizeSwitchingAndRollback() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)

        let backend = MockInputMonitorBackend(outputDevice: speakers)
        let permission = MockMicrophonePermissionChecker(status: .authorized)
        let catalog = MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar)
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: permission,
            deviceCatalog: catalog,
            bufferSize: .frames256
        )

        // Updating buffer size while stopped stores the preset without starting a session.
        #expect(engine.bufferSize == .frames256)
        try engine.setBufferSize(.frames64)
        #expect(engine.bufferSize == .frames64)
        #expect(backend.createdSessions.isEmpty)

        // Setting the same preset is a no-op.
        try engine.setBufferSize(.frames64)
        #expect(backend.createdSessions.isEmpty)

        // Start running at 64 frames.
        _ = try engine.start(inputDevice: guitar)
        #expect(backend.createdSessions.count == 1)
        #expect(engine.actualBufferFrameSize == 64)
        let metrics64 = try #require(engine.latencyMetrics)
        #expect(metrics64.ioBufferFrameSize == 64)

        // Switch to 512 frames while running -> tears down 64-frame session, starts 512-frame session.
        try engine.setBufferSize(.frames512)
        #expect(backend.createdSessions.count == 2)
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(backend.createdSessions[1].teardownCount == 0)
        #expect(engine.bufferSize == .frames512)
        #expect(engine.actualBufferFrameSize == 512)
        let metrics512 = try #require(engine.latencyMetrics)
        #expect(metrics512.ioBufferFrameSize == 512)
        #expect(metrics512.totalRoundTripLatencySeconds > metrics64.totalRoundTripLatencySeconds)

        // Failed buffer size switch rolls back bufferSize to previous preset and leaves engine stopped.
        backend.nextError = InputMonitorError.ioProcCreationFailed(status: -1)
        #expect(throws: InputMonitorError.ioProcCreationFailed(status: -1)) {
            try engine.setBufferSize(.frames128)
        }
        #expect(engine.bufferSize == .frames512)
        #expect(engine.state == .stopped)
        #expect(backend.createdSessions[1].teardownCount == 1)
        #expect(engine.latencyMetrics == nil)
    }

    @Test("Exposes live level snapshot and latency metrics while running and tears down automatically on deinit")
    func levelLatencyReportingAndDeinitCleanup() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)

        let backend = MockInputMonitorBackend(outputDevice: speakers)
        let permission = MockMicrophonePermissionChecker(status: .authorized)
        let catalog = MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar)

        do {
            let engine = InputMonitorAudioEngine(
                backend: backend,
                permissionChecker: permission,
                deviceCatalog: catalog
            )
            _ = try engine.start(inputDevice: guitar)
            let session = try #require(backend.createdSessions.first)

            let liveLevel = InputMonitorLevelSnapshot(
                leftPeak: 0.85,
                rightPeak: 0.85,
                leftRMS: 0.5,
                rightRMS: 0.5,
                isClipping: false,
                frameCount: 128
            )
            session.levelSnapshot = liveLevel
            #expect(engine.levelSnapshot == liveLevel)

            let liveMetrics = InputMonitorLatencyMetrics(
                inputDeviceLatencySeconds: 0.001,
                audioIOBufferLatencySeconds: 0.006,
                outputDeviceLatencySeconds: 0.002,
                sampleRate: 48_000,
                ioBufferFrameSize: 128,
                isAggregateDevice: true,
                isMeasured: true
            )
            session.latencyMetrics = liveMetrics
            #expect(engine.latencyMetrics == liveMetrics)
            #expect(abs((engine.latencyMetrics?.totalRoundTripLatencyMilliseconds ?? 0) - 9.0) < 1e-6)
        }

        // Engine deallocation automatically tears down the active session.
        #expect(backend.createdSessions.count == 1)
        #expect(backend.createdSessions[0].teardownCount == 1)
    }

    @Test("Stops safely and notifies when active input device disconnects, including during pending reconfiguration")
    func inputDeviceDisconnectStopsSafelyAndNotifies() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)
        let headphones = AudioOutputDevice(id: 30, uid: "Headphones", name: "Headphones", sampleRate: 48_000)

        let backend = MockInputMonitorBackend(outputDevice: speakers)
        let monitorFactory = MockInputMonitorSessionMonitorFactory()
        let observedOutput = LockedBox<AudioOutputDevice?>(speakers)
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: MockMicrophonePermissionChecker(status: .authorized),
            deviceCatalog: MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar),
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0.08,
            reconfigurationRetryDelay: 0,
            currentOutputDeviceProvider: { observedOutput.value }
        )

        let recorder = InputMonitorEventRecorder()
        engine.setEventHandler { event in
            recorder.record(event)
        }

        // Case 1: Active input disconnect tears down session & monitor immediately and stops.
        _ = try engine.start(inputDevice: guitar)
        #expect(monitorFactory.monitors.count == 1)
        monitorFactory.monitors[0].emit(.inputDeviceDisconnected(guitar))

        #expect(engine.state == .stopped)
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(monitorFactory.monitors[0].stopCount == 1)
        #expect(recorder.contains(.inputDeviceDisconnected(guitar)))
        #expect(recorder.events.last == .stateChanged(.stopped))

        // Late events from stale monitor after disconnect must be ignored.
        monitorFactory.monitors[0].emit(.defaultOutputDeviceChanged)
        #expect(engine.state == .stopped)
        #expect(backend.createdSessions.count == 1)

        // Case 2: Shared full-duplex device reporting outputDeviceDisconnected with input's ID stops safely.
        let scarlettOut = AudioOutputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", sampleRate: 48_000)
        backend.outputDevice = scarlettOut
        observedOutput.value = scarlettOut
        _ = try engine.start(inputDevice: guitar)
        #expect(!engine.isUsingAggregateDevice)

        monitorFactory.monitors[1].emit(.outputDeviceDisconnected(deviceID: 10))
        #expect(engine.state == .stopped)
        #expect(backend.createdSessions[1].teardownCount == 1)
        #expect(monitorFactory.monitors[1].stopCount == 1)

        // Case 3: Input disconnect while output switch reconfiguration is debouncing cancels recovery.
        backend.outputDevice = speakers
        observedOutput.value = speakers
        _ = try engine.start(inputDevice: guitar)
        backend.outputDevice = headphones
        observedOutput.value = headphones
        monitorFactory.monitors[2].emit(.defaultOutputDeviceChanged)
        #expect(engine.state.isReconfiguring)

        monitorFactory.monitors[2].emit(.inputDeviceDisconnected(guitar))
        #expect(engine.state == .stopped)
        #expect(backend.createdSessions[2].teardownCount == 1)
        #expect(monitorFactory.monitors[2].stopCount == 1)

        // Wait past debounce window to confirm no stray session was created.
        Thread.sleep(forTimeInterval: 0.12)
        #expect(backend.createdSessions.count == 3)
        #expect(engine.state == .stopped)
    }

    @Test("Reconfigures with debounce across single-device and Private Aggregate topologies on default output switch")
    func defaultOutputSwitchReconfiguresWithTopologySwitchingAndDebounce() throws {
        let scarlettIn = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)
        let scarlettOut = AudioOutputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", sampleRate: 48_000)
        let headphones = AudioOutputDevice(id: 30, uid: "USBHeadphones", name: "USB Headphones", sampleRate: 44_100)

        let backend = MockInputMonitorBackend(outputDevice: speakers)
        let monitorFactory = MockInputMonitorSessionMonitorFactory()
        let observedOutput = LockedBox<AudioOutputDevice?>(speakers)
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: MockMicrophonePermissionChecker(status: .authorized),
            deviceCatalog: MockInputDeviceCatalog(devices: [scarlettIn], defaultDevice: scarlettIn),
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0.03,
            reconfigurationRetryDelay: 0,
            maxReconfigurationRetries: 1,
            currentOutputDeviceProvider: { observedOutput.value }
        )

        // Start in aggregate topology (Scarlett input + BuiltInSpeakers output).
        _ = try engine.start(inputDevice: scarlettIn)
        #expect(engine.isUsingAggregateDevice)
        #expect(monitorFactory.monitors.count == 1)

        // Spurious notification with equivalent output device is ignored.
        monitorFactory.monitors[0].emit(.defaultOutputDeviceChanged)
        #expect(engine.state.isRunning)
        #expect(backend.createdSessions.count == 1)

        // Burst of multiple events within debounce window coalesces into one reconfiguration:
        // Aggregate (Scarlett + Speakers) -> Single-device (Scarlett + Scarlett).
        let singleRecovered = DispatchSemaphore(value: 0)
        let recorder = InputMonitorEventRecorder()
        engine.setEventHandler { event in
            recorder.record(event)
            if case .reconfigured = event {
                singleRecovered.signal()
            }
        }

        backend.outputDevice = scarlettOut
        observedOutput.value = scarlettOut
        monitorFactory.monitors[0].emit(.defaultOutputDeviceChanged)
        monitorFactory.monitors[0].emit(.outputDeviceConfigurationChanged(deviceID: speakers.id))
        monitorFactory.monitors[0].emit(.defaultOutputDeviceChanged)
        #expect(engine.state.isReconfiguring)
        #expect(engine.state.isActive)
        #expect(engine.state.activeInputDevice == scarlettIn)
        #expect(engine.state.activeOutputDevice == nil)
        #expect(engine.actualBufferFrameSize == nil)
        #expect(!engine.isUsingAggregateDevice)

        #expect(singleRecovered.wait(timeout: .now() + 2.0) == .success)
        #expect(backend.createdSessions.count == 2)
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(backend.createdSessions[1].teardownCount == 0)
        #expect(monitorFactory.monitors.count == 2)
        #expect(monitorFactory.monitors[0].stopCount == 1)
        #expect(monitorFactory.monitors[1].stopCount == 0)
        #expect(!engine.isUsingAggregateDevice)
        #expect(
            engine.state == .running(inputDevice: scarlettIn, outputDevice: scarlettOut, bufferSize: .frames128)
        )
        #expect(
            recorder.contains(
                .reconfigured(
                    reason: .defaultOutputDeviceChanged,
                    inputDevice: scarlettIn,
                    outputDevice: scarlettOut,
                    isAggregateDevice: false
                )
            )
        )

        // Switch back from Single-device -> Private Aggregate (Scarlett + USB Headphones).
        let aggregateRecovered = DispatchSemaphore(value: 0)
        engine.setEventHandler { event in
            recorder.record(event)
            if case .reconfigured = event {
                aggregateRecovered.signal()
            }
        }

        backend.outputDevice = headphones
        observedOutput.value = headphones
        monitorFactory.monitors[1].emit(.defaultOutputDeviceChanged)

        #expect(aggregateRecovered.wait(timeout: .now() + 2.0) == .success)
        #expect(backend.createdSessions.count == 3)
        #expect(backend.createdSessions[1].teardownCount == 1)
        #expect(engine.isUsingAggregateDevice)
        #expect(
            engine.state == .running(inputDevice: scarlettIn, outputDevice: headphones, bufferSize: .frames128)
        )
        #expect(
            recorder.contains(
                .reconfigured(
                    reason: .defaultOutputDeviceChanged,
                    inputDevice: scarlettIn,
                    outputDevice: headphones,
                    isAggregateDevice: true
                )
            )
        )
    }

    @Test("Tears down immediately on output disconnect and recovers via bounded retries")
    func outputDisconnectTearsDownImmediatelyAndRecoversWithRetry() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let usbHeadset = AudioOutputDevice(id: 50, uid: "USBHeadset", name: "USB Headset", sampleRate: 48_000)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)

        let backend = MockInputMonitorBackend(outputDevice: usbHeadset)
        let monitorFactory = MockInputMonitorSessionMonitorFactory()
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: MockMicrophonePermissionChecker(status: .authorized),
            deviceCatalog: MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar),
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0.02,
            reconfigurationRetryDelay: 0.01,
            maxReconfigurationRetries: 2,
            currentOutputDeviceProvider: { speakers }
        )

        _ = try engine.start(inputDevice: guitar)

        let recovered = DispatchSemaphore(value: 0)
        let recorder = InputMonitorEventRecorder()
        engine.setEventHandler { event in
            recorder.record(event)
            if case .reconfigured = event {
                recovered.signal()
            }
        }

        backend.outputDevice = speakers
        backend.queuedErrors = [.noDefaultOutputDevice, .ioStartFailed(status: -1)]
        monitorFactory.monitors[0].emit(.outputDeviceDisconnected(deviceID: usbHeadset.id))

        // Session is torn down synchronously on output disconnect before debounce finishes.
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(
            engine.state
                == .reconfiguring(
                    inputDevice: guitar,
                    bufferSize: .frames128,
                    reason: .outputDeviceDisconnected
                )
        )

        #expect(recovered.wait(timeout: .now() + 2.0) == .success)
        // Initial start (1) + 2 failed attempts + 1 successful retry = 4 attempts.
        #expect(backend.startAttemptCount == 4)
        #expect(engine.state == .running(inputDevice: guitar, outputDevice: speakers, bufferSize: .frames128))
        #expect(
            recorder.contains(
                .reconfigured(
                    reason: .outputDeviceDisconnected,
                    inputDevice: guitar,
                    outputDevice: speakers,
                    isAggregateDevice: true
                )
            )
        )
    }

    @Test("Reinitializes cleanly on input/output sample-rate and stream configuration changes while ignoring no-ops")
    func sampleRateAndStreamConfigurationChangesReconfigureSession() throws {
        let guitar48k = Self.makeInputDevice(
            id: 10,
            uid: "Scarlett-2i2",
            name: "Scarlett 2i2",
            channels: 2,
            sampleRate: 48_000,
            isDefault: true
        )
        let guitar96k = Self.makeInputDevice(
            id: 10,
            uid: "Scarlett-2i2",
            name: "Scarlett 2i2",
            channels: 2,
            sampleRate: 96_000,
            isDefault: true
        )
        let guitar4ch = Self.makeInputDevice(
            id: 10,
            uid: "Scarlett-2i2",
            name: "Scarlett 2i2",
            channels: 4,
            sampleRate: 96_000,
            isDefault: true
        )
        let dac48k = AudioOutputDevice(id: 20, uid: "USBDAC", name: "USB DAC", sampleRate: 48_000)
        let dac44k = AudioOutputDevice(id: 20, uid: "USBDAC", name: "USB DAC", sampleRate: 44_100)

        let backend = MockInputMonitorBackend(outputDevice: dac48k)
        let monitorFactory = MockInputMonitorSessionMonitorFactory()
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: MockMicrophonePermissionChecker(status: .authorized),
            deviceCatalog: MockInputDeviceCatalog(devices: [guitar48k], defaultDevice: guitar48k),
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0,
            maxReconfigurationRetries: 1,
            currentOutputDeviceProvider: { dac48k }
        )

        _ = try engine.start(inputDevice: guitar48k)

        // Same sample rates on input and output are ignored.
        monitorFactory.monitors[0].emit(.inputDeviceSampleRateChanged(deviceID: 10, sampleRate: 48_000))
        monitorFactory.monitors[0].emit(.outputDeviceSampleRateChanged(deviceID: 20, sampleRate: 48_000))
        #expect(backend.createdSessions.count == 1)

        // 1. Input sample rate changes 48k -> 96k.
        let step1 = DispatchSemaphore(value: 0)
        let recorder = InputMonitorEventRecorder()
        engine.setEventHandler { event in
            recorder.record(event)
            if case .reconfigured = event {
                step1.signal()
            }
        }
        backend.resolvedInputOverride = guitar96k
        monitorFactory.monitors[0].emit(.inputDeviceSampleRateChanged(deviceID: 10, sampleRate: 96_000))
        #expect(step1.wait(timeout: .now() + 2.0) == .success)
        #expect(engine.state.activeInputDevice == guitar96k)
        #expect(
            recorder.contains(
                .reconfigured(
                    reason: .inputSampleRateChanged(previous: 48_000, current: 96_000),
                    inputDevice: guitar96k,
                    outputDevice: dac48k,
                    isAggregateDevice: true
                )
            )
        )

        // 2. Output sample rate changes 48k -> 44.1k.
        let step2 = DispatchSemaphore(value: 0)
        engine.setEventHandler { event in
            recorder.record(event)
            if case .reconfigured = event {
                step2.signal()
            }
        }
        backend.outputDevice = dac44k
        monitorFactory.monitors[1].emit(.outputDeviceSampleRateChanged(deviceID: 20, sampleRate: 44_100))
        #expect(step2.wait(timeout: .now() + 2.0) == .success)
        #expect(engine.state.activeOutputDevice == dac44k)
        #expect(
            recorder.contains(
                .reconfigured(
                    reason: .outputSampleRateChanged(previous: 48_000, current: 44_100),
                    inputDevice: guitar96k,
                    outputDevice: dac44k,
                    isAggregateDevice: true
                )
            )
        )

        // 3. Input stream configuration change (2ch -> 4ch).
        let step3 = DispatchSemaphore(value: 0)
        engine.setEventHandler { event in
            recorder.record(event)
            if case .reconfigured = event {
                step3.signal()
            }
        }
        backend.resolvedInputOverride = guitar4ch
        monitorFactory.monitors[2].emit(.inputDeviceConfigurationChanged(deviceID: 10))
        #expect(step3.wait(timeout: .now() + 2.0) == .success)
        #expect(engine.state.activeInputDevice == guitar4ch)
        #expect(
            recorder.contains(
                .reconfigured(
                    reason: .inputStreamConfigurationChanged,
                    inputDevice: guitar4ch,
                    outputDevice: dac44k,
                    isAggregateDevice: true
                )
            )
        )

        // 4. Output stream configuration change.
        let step4 = DispatchSemaphore(value: 0)
        engine.setEventHandler { event in
            recorder.record(event)
            if case .reconfigured = event {
                step4.signal()
            }
        }
        monitorFactory.monitors[3].emit(.outputDeviceConfigurationChanged(deviceID: 20))
        #expect(step4.wait(timeout: .now() + 2.0) == .success)
        #expect(
            recorder.contains(
                .reconfigured(
                    reason: .outputStreamConfigurationChanged,
                    inputDevice: guitar4ch,
                    outputDevice: dac44k,
                    isAggregateDevice: true
                )
            )
        )
        #expect(backend.createdSessions.count == 5)
        for index in 0..<4 {
            #expect(backend.createdSessions[index].teardownCount == 1)
            #expect(monitorFactory.monitors[index].stopCount == 1)
        }
    }

    @Test("Stops safely and emits reconfigurationFailed on retry exhaustion, unavailable input, or revoked permission")
    func reconfigurationFailureStopsSafelyOnRetryExhaustionOrNonRetryableError() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)

        let backend = MockInputMonitorBackend(outputDevice: speakers)
        let permission = MockMicrophonePermissionChecker(status: .authorized)
        let monitorFactory = MockInputMonitorSessionMonitorFactory()
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: permission,
            deviceCatalog: MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar),
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0,
            maxReconfigurationRetries: 1,
            currentOutputDeviceProvider: { nil }
        )

        // Case 1: Retryable errors exceed maxReconfigurationRetries (initial attempt + 1 retry).
        _ = try engine.start(inputDevice: guitar)
        let failedRetry = DispatchSemaphore(value: 0)
        let recorder = InputMonitorEventRecorder()
        engine.setEventHandler { event in
            recorder.record(event)
            if case .reconfigurationFailed = event {
                failedRetry.signal()
            }
        }
        let attemptsBefore1 = backend.startAttemptCount
        backend.queuedErrors = [
            .ioStartFailed(status: -1),
            .ioStartFailed(status: -2),
        ]
        monitorFactory.monitors[0].emit(.defaultOutputDeviceChanged)

        #expect(failedRetry.wait(timeout: .now() + 2.0) == .success)
        #expect(backend.startAttemptCount == attemptsBefore1 + 2)
        #expect(engine.state == .stopped)
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(monitorFactory.monitors[0].stopCount == 1)
        #expect(
            recorder.contains(
                .reconfigurationFailed(
                    reason: .defaultOutputDeviceChanged,
                    error: .ioStartFailed(status: -2)
                )
            )
        )

        // Case 2: Non-retryable inputDeviceUnavailable stops immediately without consuming retries.
        _ = try engine.start(inputDevice: guitar)
        let failedNonRetryable = DispatchSemaphore(value: 0)
        let attemptsBefore2 = backend.startAttemptCount
        engine.setEventHandler { event in
            recorder.record(event)
            if case .reconfigurationFailed = event {
                failedNonRetryable.signal()
            }
        }
        backend.queuedErrors = [
            .inputDeviceUnavailable(name: guitar.name),
            .ioStartFailed(status: -99),
        ]
        monitorFactory.monitors[1].emit(.outputDeviceConfigurationChanged(deviceID: speakers.id))

        #expect(failedNonRetryable.wait(timeout: .now() + 2.0) == .success)
        #expect(backend.startAttemptCount == attemptsBefore2 + 1)
        #expect(engine.state == .stopped)
        #expect(
            recorder.contains(
                .reconfigurationFailed(
                    reason: .outputStreamConfigurationChanged,
                    error: .inputDeviceUnavailable(name: guitar.name)
                )
            )
        )
        backend.queuedErrors = []

        // Case 3: Microphone permission revoked before reconfiguration runs stops immediately.
        _ = try engine.start(inputDevice: guitar)
        let failedPermission = DispatchSemaphore(value: 0)
        let attemptsBefore3 = backend.startAttemptCount
        engine.setEventHandler { event in
            recorder.record(event)
            if case .reconfigurationFailed = event {
                failedPermission.signal()
            }
        }
        permission.status = .denied
        monitorFactory.monitors[2].emit(.defaultOutputDeviceChanged)

        #expect(failedPermission.wait(timeout: .now() + 2.0) == .success)
        #expect(backend.startAttemptCount == attemptsBefore3)
        #expect(engine.state == .stopped)
        #expect(
            recorder.contains(
                .reconfigurationFailed(
                    reason: .defaultOutputDeviceChanged,
                    error: .microphonePermissionDenied(status: .denied)
                )
            )
        )
    }

    @Test("Manual stop, start, and buffer changes cancel pending or in-flight reconfiguration via generation guards")
    func manualControlCancelsPendingAndInFlightReconfiguration() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let usbMic = Self.makeInputDevice(id: 11, uid: "USB-Mic", name: "USB Mic", channels: 1)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)
        let headphones = AudioOutputDevice(id: 30, uid: "Headphones", name: "Headphones", sampleRate: 48_000)

        let backend = MockInputMonitorBackend(outputDevice: speakers)
        let monitorFactory = MockInputMonitorSessionMonitorFactory()
        let observedOutput = LockedBox<AudioOutputDevice?>(headphones)
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: MockMicrophonePermissionChecker(status: .authorized),
            deviceCatalog: MockInputDeviceCatalog(devices: [guitar, usbMic], defaultDevice: guitar),
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0.08,
            reconfigurationRetryDelay: 0.05,
            currentOutputDeviceProvider: { observedOutput.value }
        )

        // 1. Manual stop during debounce cancels pending recovery cleanly.
        _ = try engine.start(inputDevice: guitar)
        backend.outputDevice = headphones
        observedOutput.value = headphones
        monitorFactory.monitors[0].emit(.defaultOutputDeviceChanged)
        #expect(engine.state.isReconfiguring)

        engine.stop()
        #expect(engine.state == .stopped)
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(monitorFactory.monitors[0].stopCount == 1)

        Thread.sleep(forTimeInterval: 0.12)
        #expect(backend.createdSessions.count == 1)
        #expect(engine.state == .stopped)

        // 2. Manual start / switchInputDevice during debounce supersedes pending reconfiguration.
        backend.outputDevice = speakers
        observedOutput.value = speakers
        _ = try engine.start(inputDevice: guitar)
        backend.outputDevice = headphones
        observedOutput.value = headphones
        monitorFactory.monitors[1].emit(.defaultOutputDeviceChanged)
        #expect(engine.state.isReconfiguring)

        _ = try engine.switchInputDevice(to: usbMic)
        #expect(engine.state == .running(inputDevice: usbMic, outputDevice: headphones, bufferSize: .frames128))
        Thread.sleep(forTimeInterval: 0.12)
        // Only initial session + usbMic session were created after restart.
        #expect(backend.createdSessions.count == 3)
        #expect(engine.state == .running(inputDevice: usbMic, outputDevice: headphones, bufferSize: .frames128))

        // 3. Manual setBufferSize during debounce cancels old reconfiguration and restarts with new preset.
        backend.outputDevice = speakers
        observedOutput.value = speakers
        monitorFactory.monitors[2].emit(.defaultOutputDeviceChanged)
        #expect(engine.state.isReconfiguring)

        try engine.setBufferSize(.frames256)
        #expect(engine.state == .running(inputDevice: usbMic, outputDevice: speakers, bufferSize: .frames256))
        Thread.sleep(forTimeInterval: 0.12)
        #expect(backend.createdSessions.count == 4)
        #expect(engine.state == .running(inputDevice: usbMic, outputDevice: speakers, bufferSize: .frames256))

        // 4. Manual stop while backend.startSession is in-flight tears down the newly created session on return.
        let enteredBackend = DispatchSemaphore(value: 0)
        let releaseBackend = DispatchSemaphore(value: 0)
        let gateOnce = LockedBox<Bool>(true)
        backend.onStartSession = {
            if gateOnce.value {
                gateOnce.value = false
                enteredBackend.signal()
                _ = releaseBackend.wait(timeout: .now() + 2.0)
            }
        }

        let inFlightEngine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: MockMicrophonePermissionChecker(status: .authorized),
            deviceCatalog: MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar),
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0,
            currentOutputDeviceProvider: { headphones }
        )
        // Start initially without blocking.
        gateOnce.value = false
        _ = try inFlightEngine.start(inputDevice: guitar)
        let countBeforeInFlight = backend.createdSessions.count

        // Arm the gate for the reconfiguration call.
        gateOnce.value = true
        let latestMonitor = try #require(monitorFactory.monitors.last)
        latestMonitor.emit(.defaultOutputDeviceChanged)

        #expect(enteredBackend.wait(timeout: .now() + 2.0) == .success)
        // Stop engine while startSession is blocked inside reconfigurationQueue.
        inFlightEngine.stop()
        #expect(inFlightEngine.state == .stopped)
        releaseBackend.signal()

        // Wait briefly for the background work item to finish and observe that the stale session was torn down.
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            if backend.createdSessions.count > countBeforeInFlight,
                backend.createdSessions[countBeforeInFlight].teardownCount == 1
            {
                break
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(backend.createdSessions.count == countBeforeInFlight + 1)
        #expect(backend.createdSessions[countBeforeInFlight].teardownCount == 1)
        #expect(inFlightEngine.state == .stopped)
        backend.onStartSession = nil
        engine.stop()
    }

    @Test("Switches explicit output device while running, preserves parameters and buffer size, and switches topology")
    func explicitOutputDeviceSelectionSwitchingPreservesParametersAndTopology() throws {
        let scarlettIn = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)
        let scarlettOut = AudioOutputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", sampleRate: 48_000)
        let usbDAC = AudioOutputDevice(id: 30, uid: "USB-DAC", name: "USB DAC", sampleRate: 96_000)

        let backend = MockInputMonitorBackend(outputDevice: speakers)
        backend.availableOutputDevices = [speakers, scarlettOut, usbDAC]
        let monitorFactory = MockInputMonitorSessionMonitorFactory()
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: MockMicrophonePermissionChecker(status: .authorized),
            deviceCatalog: MockInputDeviceCatalog(devices: [scarlettIn], defaultDevice: scarlettIn),
            bufferSize: .frames256,
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0
        )

        // Default selection is .systemDefault.
        #expect(engine.outputDeviceSelection == .systemDefault)

        // Setting selection while stopped stores it without starting a session.
        engine.setOutputDeviceSelection(.device(uid: scarlettOut.uid))
        engine.setOutputDeviceSelection(.device(uid: scarlettOut.uid))  // no-op
        #expect(engine.outputDeviceSelection == .device(uid: scarlettOut.uid))
        #expect(backend.createdSessions.isEmpty)

        // Configure non-default gain, routing, and mute before starting.
        engine.setGain(1.4)
        engine.setChannelRouting(.ch1And2Stereo)
        engine.setMuted(true)

        // Start with pinned Scarlett output -> single full-duplex direct path, monitor does NOT follow default.
        let startedOutput = try engine.start(inputDevice: scarlettIn)
        #expect(startedOutput == scarlettOut)
        #expect(!engine.isUsingAggregateDevice)
        #expect(engine.bufferSize == .frames256)
        #expect(backend.recordedOutputSelections == [.device(uid: scarlettOut.uid)])
        #expect(monitorFactory.monitors.count == 1)
        #expect(monitorFactory.monitors[0].followDefaultOutputDevice == false)

        // Switch while running to distinct USB DAC -> Private Aggregate topology with all parameters preserved.
        let switchedToDAC = DispatchSemaphore(value: 0)
        let recorder = InputMonitorEventRecorder()
        engine.setEventHandler { event in
            recorder.record(event)
            if case .reconfigured = event {
                switchedToDAC.signal()
            }
        }
        engine.setOutputDeviceSelection(.device(uid: usbDAC.uid))

        #expect(switchedToDAC.wait(timeout: .now() + 2.0) == .success)
        #expect(engine.outputDeviceSelection == .device(uid: usbDAC.uid))
        #expect(engine.state == .running(inputDevice: scarlettIn, outputDevice: usbDAC, bufferSize: .frames256))
        #expect(engine.isUsingAggregateDevice)
        #expect(engine.bufferSize == .frames256)
        #expect(engine.parameters.gain == 1.4)
        #expect(engine.parameters.channelRouting == .ch1And2Stereo)
        #expect(engine.parameters.isMuted)
        #expect(monitorFactory.monitors.count == 2)
        #expect(monitorFactory.monitors[1].followDefaultOutputDevice == false)
        #expect(
            recorder.contains(
                .reconfigured(
                    reason: .outputDeviceSelectionChanged,
                    inputDevice: scarlettIn,
                    outputDevice: usbDAC,
                    isAggregateDevice: true
                )
            )
        )

        // Switch back to .systemDefault -> monitor resumes following default output.
        let switchedToDefault = DispatchSemaphore(value: 0)
        engine.setEventHandler { event in
            recorder.record(event)
            if case .reconfigured = event {
                switchedToDefault.signal()
            }
        }
        engine.setOutputDeviceSelection(.systemDefault)

        #expect(switchedToDefault.wait(timeout: .now() + 2.0) == .success)
        #expect(engine.outputDeviceSelection == .systemDefault)
        #expect(engine.state == .running(inputDevice: scarlettIn, outputDevice: speakers, bufferSize: .frames256))
        #expect(monitorFactory.monitors.count == 3)
        #expect(monitorFactory.monitors[2].followDefaultOutputDevice == true)
        engine.stop()
    }

    @Test("Switching between systemDefault and the same effective device skips reconfiguration")
    func sameEffectiveDeviceSwitchSkipsReconfiguration() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)

        let backend = MockInputMonitorBackend(outputDevice: speakers)
        backend.availableOutputDevices = [speakers]
        let monitorFactory = MockInputMonitorSessionMonitorFactory()
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: MockMicrophonePermissionChecker(status: .authorized),
            deviceCatalog: MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar),
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0,
            currentOutputDeviceProvider: { speakers }
        )

        _ = try engine.start(inputDevice: guitar)
        #expect(backend.createdSessions.count == 1)
        #expect(monitorFactory.monitors.count == 1)
        #expect(monitorFactory.monitors[0].followDefaultOutputDevice == true)

        engine.setOutputDeviceSelection(.device(uid: speakers.uid))
        #expect(engine.outputDeviceSelection == .device(uid: speakers.uid))
        #expect(backend.createdSessions.count == 1)
        #expect(backend.createdSessions[0].teardownCount == 0)
        #expect(monitorFactory.monitors.count == 2)
        #expect(monitorFactory.monitors[1].followDefaultOutputDevice == false)

        engine.setOutputDeviceSelection(.systemDefault)
        #expect(engine.outputDeviceSelection == .systemDefault)
        #expect(backend.createdSessions.count == 1)
        #expect(backend.createdSessions[0].teardownCount == 0)
        #expect(monitorFactory.monitors.count == 3)
        #expect(monitorFactory.monitors[2].followDefaultOutputDevice == true)
        engine.stop()
    }

    @Test("Ignores OS default output changes while pinned to explicit device, but follows when systemDefault")
    func pinnedOutputIgnoresDefaultOutputChanges() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)
        let usbDAC = AudioOutputDevice(id: 30, uid: "USB-DAC", name: "USB DAC", sampleRate: 48_000)

        let backend = MockInputMonitorBackend(outputDevice: speakers)
        backend.availableOutputDevices = [speakers, usbDAC]
        let monitorFactory = MockInputMonitorSessionMonitorFactory()
        let observedDefault = LockedBox<AudioOutputDevice?>(speakers)
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: MockMicrophonePermissionChecker(status: .authorized),
            deviceCatalog: MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar),
            outputDeviceSelection: .device(uid: usbDAC.uid),
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0,
            currentOutputDeviceProvider: { observedDefault.value }
        )

        _ = try engine.start(inputDevice: guitar)
        #expect(engine.state.activeOutputDevice == usbDAC)
        #expect(monitorFactory.monitors[0].followDefaultOutputDevice == false)

        // Even if a defaultOutputDeviceChanged event arrives, engine ignores it while pinned.
        observedDefault.value = speakers
        monitorFactory.monitors[0].emit(.defaultOutputDeviceChanged)
        Thread.sleep(forTimeInterval: 0.05)
        #expect(backend.createdSessions.count == 1)
        #expect(engine.state.activeOutputDevice == usbDAC)
        engine.stop()
    }

    @Test("Falls back to system default and emits notification when explicit output is missing on start or unplugged")
    func explicitOutputFallbackOnStartAndUnplug() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)
        let usbDAC = AudioOutputDevice(id: 30, uid: "USB-DAC", name: "USB DAC", sampleRate: 48_000)

        let backend = MockInputMonitorBackend(outputDevice: speakers)
        backend.availableOutputDevices = [speakers]
        let monitorFactory = MockInputMonitorSessionMonitorFactory()
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: MockMicrophonePermissionChecker(status: .authorized),
            deviceCatalog: MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar),
            outputDeviceSelection: .device(uid: "Missing-DAC"),
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0.02,
            reconfigurationRetryDelay: 0
        )

        let recorder = InputMonitorEventRecorder()
        engine.setEventHandler { event in
            recorder.record(event)
        }

        // Case 1: Missing explicit output device on start -> auto fallback to system default + notification.
        let startOutput = try engine.start(inputDevice: guitar)
        #expect(startOutput == speakers)
        #expect(engine.outputDeviceSelection == .systemDefault)
        #expect(monitorFactory.monitors.count == 1)
        #expect(monitorFactory.monitors[0].followDefaultOutputDevice == true)
        #expect(
            recorder.contains(
                .outputDeviceFallbackToSystemDefault(
                    unavailableDeviceUID: "Missing-DAC",
                    fallbackDevice: speakers
                )
            )
        )
        engine.stop()

        // Case 2: Pinned explicit output device is unplugged while running -> fallback to system default + notification.
        backend.availableOutputDevices = [speakers, usbDAC]
        engine.setOutputDeviceSelection(.device(uid: usbDAC.uid))
        _ = try engine.start(inputDevice: guitar)
        #expect(engine.outputDeviceSelection == .device(uid: usbDAC.uid))
        #expect(engine.state.activeOutputDevice == usbDAC)
        #expect(monitorFactory.monitors.last?.followDefaultOutputDevice == false)

        let fallbackNotified = DispatchSemaphore(value: 0)
        let unplugRecorder = InputMonitorEventRecorder()
        engine.setEventHandler { event in
            unplugRecorder.record(event)
            if case .outputDeviceFallbackToSystemDefault = event {
                fallbackNotified.signal()
            }
        }

        // Remove USB DAC and fire disconnect + trailing sample-rate/config noise.
        backend.availableOutputDevices = [speakers]
        let activeMonitor = try #require(monitorFactory.monitors.last)
        activeMonitor.emit(.outputDeviceDisconnected(deviceID: usbDAC.id))
        activeMonitor.emit(.outputDeviceSampleRateChanged(deviceID: usbDAC.id, sampleRate: 44_100))
        activeMonitor.emit(.outputDeviceConfigurationChanged(deviceID: usbDAC.id))

        #expect(engine.outputDeviceSelection == .systemDefault)
        #expect(fallbackNotified.wait(timeout: .now() + 2.0) == .success)
        #expect(engine.state == .running(inputDevice: guitar, outputDevice: speakers, bufferSize: .frames128))
        #expect(monitorFactory.monitors.last?.followDefaultOutputDevice == true)
        let unplugEvents = unplugRecorder.events
        let reconfiguredIndex = unplugEvents.firstIndex(
            of: .reconfigured(
                reason: .outputDeviceDisconnected,
                inputDevice: guitar,
                outputDevice: speakers,
                isAggregateDevice: true
            )
        )
        let fallbackIndex = unplugEvents.firstIndex(
            of: .outputDeviceFallbackToSystemDefault(
                unavailableDeviceUID: usbDAC.uid,
                fallbackDevice: speakers
            )
        )
        #expect(reconfiguredIndex != nil)
        #expect(fallbackIndex != nil)
        if let reconfiguredIndex, let fallbackIndex {
            #expect(reconfiguredIndex < fallbackIndex)
        }
        #expect(
            !unplugEvents.contains(where: { event in
                if case .reconfigured(let reason, _, _, _) = event {
                    return reason != .outputDeviceDisconnected
                }
                return false
            })
        )
        engine.stop()
    }

    @Test("Switching to unavailable explicit UID while running falls back to system default in order")
    func switchingToUnavailableExplicitOutputFallsBackInOrder() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)
        let usbDAC = AudioOutputDevice(id: 30, uid: "USB-DAC", name: "USB DAC", sampleRate: 48_000)

        let backend = MockInputMonitorBackend(outputDevice: speakers)
        backend.availableOutputDevices = [speakers, usbDAC]
        let monitorFactory = MockInputMonitorSessionMonitorFactory()
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: MockMicrophonePermissionChecker(status: .authorized),
            deviceCatalog: MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar),
            outputDeviceSelection: .device(uid: usbDAC.uid),
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0
        )

        _ = try engine.start(inputDevice: guitar)
        #expect(engine.outputDeviceSelection == .device(uid: usbDAC.uid))
        #expect(monitorFactory.monitors.last?.followDefaultOutputDevice == false)

        let completed = DispatchSemaphore(value: 0)
        let recorder = InputMonitorEventRecorder()
        engine.setEventHandler { event in
            recorder.record(event)
            if case .stateChanged(.running) = event {
                completed.signal()
            }
        }

        engine.setOutputDeviceSelection(.device(uid: "Missing-DAC"))

        #expect(completed.wait(timeout: .now() + 2.0) == .success)
        #expect(engine.outputDeviceSelection == .systemDefault)
        #expect(engine.state == .running(inputDevice: guitar, outputDevice: speakers, bufferSize: .frames128))
        #expect(monitorFactory.monitors.last?.followDefaultOutputDevice == true)

        let events = recorder.events
        let reconfiguredIndex = events.firstIndex(
            of: .reconfigured(
                reason: .outputDeviceSelectionChanged,
                inputDevice: guitar,
                outputDevice: speakers,
                isAggregateDevice: true
            )
        )
        let fallbackIndex = events.firstIndex(
            of: .outputDeviceFallbackToSystemDefault(
                unavailableDeviceUID: "Missing-DAC",
                fallbackDevice: speakers
            )
        )
        let runningIndex = events.firstIndex(
            of: .stateChanged(.running(inputDevice: guitar, outputDevice: speakers, bufferSize: .frames128))
        )
        #expect(reconfiguredIndex != nil)
        #expect(fallbackIndex != nil)
        #expect(runningIndex != nil)
        if let reconfiguredIndex, let fallbackIndex, let runningIndex {
            #expect(reconfiguredIndex < fallbackIndex)
            #expect(fallbackIndex < runningIndex)
        }
        engine.stop()
    }

    @Test("Explicit selection during disconnect debounce supersedes fallback notice and pins new device")
    func explicitSelectionDuringDisconnectDebounceSupersedesFallback() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)
        let usbDAC = AudioOutputDevice(id: 30, uid: "USB-DAC", name: "USB DAC", sampleRate: 48_000)
        let headphones = AudioOutputDevice(id: 40, uid: "Headphones", name: "Headphones", sampleRate: 48_000)

        let backend = MockInputMonitorBackend(outputDevice: speakers)
        backend.availableOutputDevices = [speakers, usbDAC, headphones]
        let monitorFactory = MockInputMonitorSessionMonitorFactory()
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: MockMicrophonePermissionChecker(status: .authorized),
            deviceCatalog: MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar),
            outputDeviceSelection: .device(uid: usbDAC.uid),
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0.04,
            reconfigurationRetryDelay: 0
        )

        _ = try engine.start(inputDevice: guitar)

        let recovered = DispatchSemaphore(value: 0)
        let recorder = InputMonitorEventRecorder()
        engine.setEventHandler { event in
            recorder.record(event)
            if case .stateChanged(.running) = event {
                recovered.signal()
            }
        }

        backend.availableOutputDevices = [speakers, headphones]
        monitorFactory.monitors[0].emit(.outputDeviceDisconnected(deviceID: usbDAC.id))
        engine.setOutputDeviceSelection(.device(uid: headphones.uid))

        #expect(recovered.wait(timeout: .now() + 2.0) == .success)
        #expect(engine.outputDeviceSelection == .device(uid: headphones.uid))
        #expect(engine.state == .running(inputDevice: guitar, outputDevice: headphones, bufferSize: .frames128))
        #expect(monitorFactory.monitors.map(\.followDefaultOutputDevice) == [false, false])
        #expect(
            !recorder.events.contains(where: { event in
                if case .outputDeviceFallbackToSystemDefault = event {
                    return true
                }
                return false
            })
        )
        #expect(
            recorder.contains(
                .reconfigured(
                    reason: .outputDeviceSelectionChanged,
                    inputDevice: guitar,
                    outputDevice: headphones,
                    isAggregateDevice: true
                )
            )
        )
        engine.stop()
    }

    @Test("Disconnect fallback notice survives transient retryable recovery errors")
    func disconnectFallbackNoticeSurvivesTransientRetry() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)
        let usbDAC = AudioOutputDevice(id: 30, uid: "USB-DAC", name: "USB DAC", sampleRate: 48_000)

        let backend = MockInputMonitorBackend(outputDevice: speakers)
        backend.availableOutputDevices = [speakers, usbDAC]
        let monitorFactory = MockInputMonitorSessionMonitorFactory()
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: MockMicrophonePermissionChecker(status: .authorized),
            deviceCatalog: MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar),
            outputDeviceSelection: .device(uid: usbDAC.uid),
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0.02,
            reconfigurationRetryDelay: 0.01,
            maxReconfigurationRetries: 2
        )

        _ = try engine.start(inputDevice: guitar)

        let recovered = DispatchSemaphore(value: 0)
        let recorder = InputMonitorEventRecorder()
        engine.setEventHandler { event in
            recorder.record(event)
            if case .stateChanged(.running) = event {
                recovered.signal()
            }
        }

        backend.availableOutputDevices = [speakers]
        backend.queuedErrors = [.noDefaultOutputDevice]
        monitorFactory.monitors[0].emit(.outputDeviceDisconnected(deviceID: usbDAC.id))

        #expect(recovered.wait(timeout: .now() + 2.0) == .success)
        #expect(backend.startAttemptCount == 3)
        #expect(engine.outputDeviceSelection == .systemDefault)
        #expect(engine.state == .running(inputDevice: guitar, outputDevice: speakers, bufferSize: .frames128))
        #expect(monitorFactory.monitors.map(\.followDefaultOutputDevice) == [false, true])

        let events = recorder.events
        let reconfiguredIndex = events.firstIndex(
            of: .reconfigured(
                reason: .outputDeviceDisconnected,
                inputDevice: guitar,
                outputDevice: speakers,
                isAggregateDevice: true
            )
        )
        let fallbackIndex = events.firstIndex(
            of: .outputDeviceFallbackToSystemDefault(
                unavailableDeviceUID: usbDAC.uid,
                fallbackDevice: speakers
            )
        )
        #expect(reconfiguredIndex != nil)
        #expect(fallbackIndex != nil)
        if let reconfiguredIndex, let fallbackIndex {
            #expect(reconfiguredIndex < fallbackIndex)
        }
        engine.stop()
    }

    @Test("Debounces rapid output device selection changes while running")
    func debouncesRapidOutputDeviceSelectionChanges() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)
        let usbDAC = AudioOutputDevice(id: 30, uid: "USB-DAC", name: "USB DAC", sampleRate: 48_000)
        let headphones = AudioOutputDevice(id: 40, uid: "Headphones", name: "Headphones", sampleRate: 48_000)

        let backend = MockInputMonitorBackend(outputDevice: speakers)
        backend.availableOutputDevices = [speakers, usbDAC, headphones]
        let monitorFactory = MockInputMonitorSessionMonitorFactory()
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: MockMicrophonePermissionChecker(status: .authorized),
            deviceCatalog: MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar),
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0.04,
            reconfigurationRetryDelay: 0
        )

        _ = try engine.start(inputDevice: guitar)

        let completed = DispatchSemaphore(value: 0)
        engine.setEventHandler { event in
            if case .stateChanged(.running) = event {
                completed.signal()
            }
        }

        engine.setOutputDeviceSelection(.device(uid: usbDAC.uid))
        engine.setOutputDeviceSelection(.device(uid: headphones.uid))

        #expect(completed.wait(timeout: .now() + 2.0) == .success)
        #expect(backend.recordedOutputSelections == [.systemDefault, .device(uid: headphones.uid)])
        #expect(backend.createdSessions.count == 2)
        #expect(engine.outputDeviceSelection == .device(uid: headphones.uid))
        #expect(engine.state == .running(inputDevice: guitar, outputDevice: headphones, bufferSize: .frames128))
        engine.stop()
    }

    @Test("Reacts to active output sample rate changes while keeping explicit device pinned")
    func reactsToActiveOutputSampleRateChangeWhilePinned() throws {
        let guitar = Self.makeInputDevice(id: 10, uid: "Scarlett-2i2", name: "Scarlett 2i2", isDefault: true)
        let speakers = AudioOutputDevice(id: 20, uid: "BuiltInSpeakers", name: "Speakers", sampleRate: 48_000)
        let usbDAC48 = AudioOutputDevice(id: 30, uid: "USB-DAC", name: "USB DAC", sampleRate: 48_000)
        let usbDAC96 = AudioOutputDevice(id: 30, uid: "USB-DAC", name: "USB DAC", sampleRate: 96_000)

        let backend = MockInputMonitorBackend(outputDevice: speakers)
        backend.availableOutputDevices = [speakers, usbDAC48]
        let monitorFactory = MockInputMonitorSessionMonitorFactory()
        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: MockMicrophonePermissionChecker(status: .authorized),
            deviceCatalog: MockInputDeviceCatalog(devices: [guitar], defaultDevice: guitar),
            outputDeviceSelection: .device(uid: usbDAC48.uid),
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0
        )

        _ = try engine.start(inputDevice: guitar)

        let reconfigured = DispatchSemaphore(value: 0)
        let recorder = InputMonitorEventRecorder()
        engine.setEventHandler { event in
            recorder.record(event)
            if case .stateChanged(.running) = event {
                reconfigured.signal()
            }
        }

        backend.availableOutputDevices = [speakers, usbDAC96]
        monitorFactory.monitors[0].emit(.outputDeviceSampleRateChanged(deviceID: usbDAC48.id, sampleRate: 96_000))

        #expect(reconfigured.wait(timeout: .now() + 2.0) == .success)
        #expect(engine.outputDeviceSelection == .device(uid: usbDAC48.uid))
        #expect(engine.state == .running(inputDevice: guitar, outputDevice: usbDAC96, bufferSize: .frames128))
        #expect(monitorFactory.monitors.map(\.followDefaultOutputDevice) == [false, false])
        #expect(
            recorder.contains(
                .reconfigured(
                    reason: .outputSampleRateChanged(previous: 48_000, current: 96_000),
                    inputDevice: guitar,
                    outputDevice: usbDAC96,
                    isAggregateDevice: true
                )
            )
        )
        engine.stop()
    }

    @Test("Default protocol extensions preserve backward compatibility for minimal stubs")
    func protocolDefaultsPreserveBackwardCompatibility() throws {
        let inputDevice = Self.makeInputDevice(id: 10, uid: "Stub-In", name: "Stub In", isDefault: true)
        let stubBackend = MinimalStubInputMonitorBackend()
        let session = try stubBackend.startSession(
            inputDevice: inputDevice,
            bufferSize: .frames128,
            controlStore: InputMonitorControlStore(),
            outputDeviceSelection: .device(uid: "Ignored-UID")
        )
        #expect(session.outputDeviceResolution.device == session.outputDevice)
        #expect(!session.outputDeviceResolution.didFallbackToSystemDefault)
        #expect(session.outputDeviceResolution.unavailableDeviceUID == nil)
        session.teardown()
    }

    // MARK: - Helpers

    private static func makeInputDevice(
        id: AudioDeviceID,
        uid: String,
        name: String,
        channels: Int = 2,
        sampleRate: Double = 48_000,
        transportType: AudioDeviceTransportType = .usb,
        isDefault: Bool = false
    ) -> AudioInputDevice {
        AudioInputDevice(
            id: id,
            uid: uid,
            name: name,
            inputChannelCount: channels,
            sampleRate: sampleRate,
            transportType: transportType,
            isDefault: isDefault
        )
    }
}

// MARK: - Mocks

private final class MinimalStubInputMonitorSession: InputMonitorSession, @unchecked Sendable {
    let inputDevice: AudioInputDevice
    let outputDevice = AudioOutputDevice(id: 1, uid: "Stub-Out", name: "Stub Out", sampleRate: 48_000)
    let requestedBufferSize: InputMonitorBufferSize
    let actualBufferFrameSize: UInt32
    let isAggregateDevice = false

    init(inputDevice: AudioInputDevice, bufferSize: InputMonitorBufferSize) {
        self.inputDevice = inputDevice
        self.requestedBufferSize = bufferSize
        self.actualBufferFrameSize = bufferSize.rawValue
    }

    func teardown() {}
}

private final class MinimalStubInputMonitorBackend: InputMonitorBackend, @unchecked Sendable {
    func startSession(
        inputDevice: AudioInputDevice,
        bufferSize: InputMonitorBufferSize,
        controlStore: InputMonitorControlStore
    ) throws -> any InputMonitorSession {
        MinimalStubInputMonitorSession(inputDevice: inputDevice, bufferSize: bufferSize)
    }
}

private final class MockMicrophonePermissionChecker: MicrophonePermissionChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var _status: MicrophonePermissionStatus
    private var _requestResult: MicrophonePermissionStatus
    private var _requestAccessCallCount = 0

    var status: MicrophonePermissionStatus {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _status
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _status = newValue
        }
    }

    var requestAccessCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _requestAccessCallCount
    }

    init(
        status: MicrophonePermissionStatus,
        requestResult: MicrophonePermissionStatus? = nil
    ) {
        self._status = status
        self._requestResult = requestResult ?? status
    }

    func checkStatus() -> MicrophonePermissionStatus {
        status
    }

    func requestAccess() async -> MicrophonePermissionStatus {
        lock.withLock {
            _requestAccessCallCount += 1
            _status = _requestResult
            return _status
        }
    }

    var systemSettingsURL: URL? {
        URL(string: AVFoundationMicrophonePermissionChecker.microphonePrivacySettingsURLString)
    }
}

private final class MockInputDeviceCatalog: AudioInputDeviceCataloging, @unchecked Sendable {
    private let lock = NSLock()
    private var _devices: [AudioInputDevice]
    private var _defaultDevice: AudioInputDevice?
    private var _nextError: (any Error)?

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

    init(devices: [AudioInputDevice], defaultDevice: AudioInputDevice?) {
        self._devices = devices
        self._defaultDevice = defaultDevice
    }

    func fetchInputDevices() throws -> [AudioInputDevice] {
        lock.lock()
        defer { lock.unlock() }
        if let error = _nextError {
            _nextError = nil
            throw error
        }
        return _devices
    }

    func fetchDefaultInputDevice() throws -> AudioInputDevice? {
        lock.lock()
        defer { lock.unlock() }
        if let error = _nextError {
            _nextError = nil
            throw error
        }
        return _defaultDevice
    }
}

private final class MockInputMonitorSession: InputMonitorSession, @unchecked Sendable {
    let inputDevice: AudioInputDevice
    let outputDeviceResolution: AudioOutputDeviceResolution
    var outputDevice: AudioOutputDevice { outputDeviceResolution.device }
    let requestedBufferSize: InputMonitorBufferSize
    let actualBufferFrameSize: UInt32
    let isAggregateDevice: Bool

    private let lock = NSLock()
    private var _levelSnapshot: InputMonitorLevelSnapshot = .silent
    private var _latencyMetrics: InputMonitorLatencyMetrics?
    private var _teardownCount = 0

    var levelSnapshot: InputMonitorLevelSnapshot {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _levelSnapshot
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _levelSnapshot = newValue
        }
    }

    var latencyMetrics: InputMonitorLatencyMetrics? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _latencyMetrics
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _latencyMetrics = newValue
        }
    }

    var teardownCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _teardownCount
    }

    init(
        inputDevice: AudioInputDevice,
        outputDeviceResolution: AudioOutputDeviceResolution,
        bufferSize: InputMonitorBufferSize,
        actualBufferFrameSize: UInt32
    ) {
        let outputDevice = outputDeviceResolution.device
        self.inputDevice = inputDevice
        self.outputDeviceResolution = outputDeviceResolution
        self.requestedBufferSize = bufferSize
        self.actualBufferFrameSize = actualBufferFrameSize
        self.isAggregateDevice = AggregateDeviceConfiguration.requiresAggregateDevice(
            inputDeviceUID: inputDevice.uid,
            outputDeviceUID: outputDevice.uid
        )
        let rate = outputDevice.sampleRate > 0 ? outputDevice.sampleRate : 48_000.0
        self._latencyMetrics = AudioLatencyCalculator.inputMonitorMetrics(
            sampleRate: rate,
            halInfo: CoreAudioDeviceLatencyInfo(
                sampleRate: rate,
                bufferFrameSize: actualBufferFrameSize,
                inputDeviceLatency: 40,
                inputSafetyOffset: 16,
                inputStreamLatency: 0,
                outputDeviceLatency: 48,
                outputSafetyOffset: 16,
                outputStreamLatency: 0
            ),
            isAggregateDevice: self.isAggregateDevice,
            measuredSnapshot: nil
        )
    }

    func teardown() {
        lock.lock()
        _teardownCount += 1
        lock.unlock()
    }
}

private final class MockInputMonitorBackend: InputMonitorBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _outputDevice: AudioOutputDevice
    private var _availableOutputDevices: [AudioOutputDevice] = []
    private var _recordedOutputSelections: [AudioOutputDeviceSelection] = []
    private var _resolvedInputOverride: AudioInputDevice?
    private var _createdSessions: [MockInputMonitorSession] = []
    private var _lastControlStore: InputMonitorControlStore?
    private var _nextError: (any Error)?
    private var _queuedErrors: [InputMonitorError] = []
    private var _startAttemptCount = 0
    private var _onStartSession: (@Sendable () -> Void)?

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

    var availableOutputDevices: [AudioOutputDevice] {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _availableOutputDevices
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _availableOutputDevices = newValue
        }
    }

    var recordedOutputSelections: [AudioOutputDeviceSelection] {
        lock.lock()
        defer { lock.unlock() }
        return _recordedOutputSelections
    }

    var resolvedInputOverride: AudioInputDevice? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _resolvedInputOverride
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _resolvedInputOverride = newValue
        }
    }

    var createdSessions: [MockInputMonitorSession] {
        lock.lock()
        defer { lock.unlock() }
        return _createdSessions
    }

    var startAttemptCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _startAttemptCount
    }

    var lastControlStore: InputMonitorControlStore? {
        lock.lock()
        defer { lock.unlock() }
        return _lastControlStore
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

    var queuedErrors: [InputMonitorError] {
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

    var onStartSession: (@Sendable () -> Void)? {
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

    init(outputDevice: AudioOutputDevice) {
        self._outputDevice = outputDevice
    }

    func startSession(
        inputDevice: AudioInputDevice,
        bufferSize: InputMonitorBufferSize,
        controlStore: InputMonitorControlStore
    ) throws -> any InputMonitorSession {
        try startSession(
            inputDevice: inputDevice,
            bufferSize: bufferSize,
            controlStore: controlStore,
            outputDeviceSelection: .systemDefault
        )
    }

    func startSession(
        inputDevice: AudioInputDevice,
        bufferSize: InputMonitorBufferSize,
        controlStore: InputMonitorControlStore,
        outputDeviceSelection: AudioOutputDeviceSelection
    ) throws -> any InputMonitorSession {
        let hook: (@Sendable () -> Void)? = lock.withLock {
            _onStartSession
        }
        hook?()

        lock.lock()
        defer { lock.unlock() }
        _startAttemptCount += 1
        _recordedOutputSelections.append(outputDeviceSelection)
        if !_queuedErrors.isEmpty {
            throw _queuedErrors.removeFirst()
        }
        if let error = _nextError {
            _nextError = nil
            throw error
        }
        _lastControlStore = controlStore
        let resolvedInput = _resolvedInputOverride ?? inputDevice
        let resolution: AudioOutputDeviceResolution
        switch outputDeviceSelection {
        case .systemDefault:
            resolution = AudioOutputDeviceResolution(device: _outputDevice)
        case .device(let rawUID):
            let trimmed = rawUID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, let matched = _availableOutputDevices.first(where: { $0.uid == trimmed }) {
                resolution = AudioOutputDeviceResolution(device: matched)
            } else {
                resolution = AudioOutputDeviceResolution(
                    device: _outputDevice,
                    didFallbackToSystemDefault: true,
                    unavailableDeviceUID: trimmed.isEmpty ? nil : trimmed
                )
            }
        }
        let session = MockInputMonitorSession(
            inputDevice: resolvedInput,
            outputDeviceResolution: resolution,
            bufferSize: bufferSize,
            actualBufferFrameSize: bufferSize.rawValue
        )
        _createdSessions.append(session)
        return session
    }
}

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
}

private final class InputMonitorEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [InputMonitorEngineEvent] = []

    var events: [InputMonitorEngineEvent] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func record(_ event: InputMonitorEngineEvent) {
        lock.lock()
        recorded.append(event)
        lock.unlock()
    }

    func contains(_ event: InputMonitorEngineEvent) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return recorded.contains(event)
    }
}

private final class MockInputMonitorSessionMonitor: InputMonitorSessionMonitoring, @unchecked Sendable {
    let inputDevice: AudioInputDevice
    let outputDevice: AudioOutputDevice
    let followDefaultOutputDevice: Bool
    private let onEvent: @Sendable (InputMonitorSessionMonitorEvent) -> Void
    private let lock = NSLock()
    private var _stopCount = 0

    var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _stopCount
    }

    init(
        inputDevice: AudioInputDevice,
        outputDevice: AudioOutputDevice,
        followDefaultOutputDevice: Bool = true,
        onEvent: @escaping @Sendable (InputMonitorSessionMonitorEvent) -> Void
    ) {
        self.inputDevice = inputDevice
        self.outputDevice = outputDevice
        self.followDefaultOutputDevice = followDefaultOutputDevice
        self.onEvent = onEvent
    }

    func emit(_ event: InputMonitorSessionMonitorEvent) {
        onEvent(event)
    }

    func stop() {
        lock.lock()
        _stopCount += 1
        lock.unlock()
    }
}

private final class MockInputMonitorSessionMonitorFactory: InputMonitorSessionMonitorFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var _monitors: [MockInputMonitorSessionMonitor] = []

    var monitors: [MockInputMonitorSessionMonitor] {
        lock.lock()
        defer { lock.unlock() }
        return _monitors
    }

    func startMonitoring(
        inputDevice: AudioInputDevice,
        outputDevice: AudioOutputDevice,
        onEvent: @escaping @Sendable (InputMonitorSessionMonitorEvent) -> Void
    ) -> any InputMonitorSessionMonitoring {
        startMonitoring(
            inputDevice: inputDevice,
            outputDevice: outputDevice,
            followDefaultOutputDevice: true,
            onEvent: onEvent
        )
    }

    func startMonitoring(
        inputDevice: AudioInputDevice,
        outputDevice: AudioOutputDevice,
        followDefaultOutputDevice: Bool,
        onEvent: @escaping @Sendable (InputMonitorSessionMonitorEvent) -> Void
    ) -> any InputMonitorSessionMonitoring {
        let monitor = MockInputMonitorSessionMonitor(
            inputDevice: inputDevice,
            outputDevice: outputDevice,
            followDefaultOutputDevice: followDefaultOutputDevice,
            onEvent: onEvent
        )
        lock.lock()
        _monitors.append(monitor)
        lock.unlock()
        return monitor
    }
}
