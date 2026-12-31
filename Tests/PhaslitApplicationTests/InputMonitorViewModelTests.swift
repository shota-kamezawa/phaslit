import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitFilePlayback
import PhaslitInputMonitor
import PhaslitLiveCapture
import PhaslitLocalization
import Testing

@testable import PhaslitApplication

@Suite("InputMonitorViewModel and Integration Tests")
@MainActor
struct InputMonitorViewModelTests {
    @Test("Restores persisted settings on init while always starting stopped for feedback safety")
    func restoresPersistedSettingsAndStartsStopped() {
        let usbInterface = makeDevice(
            id: 101,
            uid: "usb-scarlett-2i2",
            name: "Scarlett 2i2",
            channels: 2,
            sampleRate: 48_000,
            transportType: .usb,
            isDefault: false
        )
        let saved = PersistedInputMonitorSettings(
            selectedInputDeviceUID: usbInterface.uid,
            channelRouting: .ch1And2Stereo,
            gain: 1.35,
            bufferSize: .frames64,
            isExpanded: true
        )
        let fixture = makeFixture(
            devices: [usbInterface],
            permissionStatus: .authorized,
            initialSettings: saved
        )

        #expect(!fixture.viewModel.isActive)
        #expect(!fixture.viewModel.isRunning)
        #expect(fixture.viewModel.engineState == .stopped)
        #expect(fixture.viewModel.selectedInputDeviceUID == usbInterface.uid)
        #expect(fixture.viewModel.channelRouting == .ch1And2Stereo)
        #expect(abs(fixture.viewModel.gain - 1.35) < 1e-5)
        #expect(fixture.viewModel.bufferSize == .frames64)
        #expect(fixture.viewModel.isExpanded)
        #expect(fixture.backend.createdSessions.isEmpty)

        fixture.viewModel.refreshInputDevices()
        #expect(fixture.viewModel.selectedInputDevice == usbInterface)
        #expect(fixture.viewModel.channelRouting == .ch1And2Stereo)
    }

    @Test("Live parameters, channel routing reconciliation, device switch, and buffer size updates behave accurately")
    func controlsAndLiveSwitching() async {
        let monoMic = makeDevice(
            id: 101,
            uid: "built-in-mic",
            name: "Built-in Mic",
            channels: 1,
            sampleRate: 48_000,
            transportType: .builtIn,
            isDefault: true
        )
        let stereoUSB = makeDevice(
            id: 202,
            uid: "usb-interface",
            name: "USB Audio Interface",
            channels: 2,
            sampleRate: 48_000,
            transportType: .usb,
            isDefault: false
        )
        let headphones = AudioOutputDevice(
            id: 300,
            uid: "usb-headphones",
            name: "USB Headphones",
            sampleRate: 48_000,
            transportType: .usb
        )

        let fixture = makeFixture(
            devices: [monoMic, stereoUSB],
            outputDevice: headphones,
            permissionStatus: .authorized
        )
        var persistedSnapshots: [PersistedInputMonitorSettings] = []
        fixture.viewModel.onSettingsChanged = { snapshot in
            persistedSnapshots.append(snapshot)
        }

        fixture.viewModel.refreshInputDevices()
        #expect(fixture.viewModel.selectedInputDevice == monoMic)
        #expect(fixture.viewModel.availableChannelRoutings == [.ch1Mono])

        // Select 2-ch USB interface and configure stereo routing before starting.
        fixture.viewModel.selectInputDevice(uid: stereoUSB.uid)
        #expect(fixture.viewModel.selectedInputDevice == stereoUSB)
        #expect(
            fixture.viewModel.availableChannelRoutings == [
                .ch1Mono,
                .ch2Mono,
                .ch1And2Stereo,
            ]
        )
        fixture.viewModel.selectChannelRouting(.ch1And2Stereo)
        #expect(fixture.viewModel.channelRouting == .ch1And2Stereo)

        await fixture.viewModel.startMonitoringAsync()
        #expect(fixture.viewModel.isRunning)
        #expect(fixture.backend.createdSessions.count == 1)
        #expect(fixture.backend.createdSessions[0].inputDevice.uid == stereoUSB.uid)

        // Gain, channel routing, and mute update lock-free without restarting the active session.
        fixture.viewModel.setGain(1.5)
        fixture.viewModel.selectChannelRouting(.ch2Mono)
        fixture.viewModel.toggleMuted()
        #expect(fixture.backend.createdSessions.count == 1)
        #expect(fixture.backend.createdSessions[0].teardownCount == 0)
        #expect(abs(fixture.engine.parameters.gain - 1.5) < 1e-5)
        #expect(fixture.engine.parameters.channelRouting == .ch2Mono)
        #expect(fixture.engine.parameters.isMuted)
        #expect(fixture.viewModel.formattedGain == "150%")

        // Updating buffer size while running safely restarts the session with the new preset.
        fixture.viewModel.selectBufferSize(.frames64)
        #expect(fixture.viewModel.bufferSize == .frames64)
        #expect(fixture.viewModel.isRunning)
        #expect(fixture.backend.createdSessions.count == 2)
        #expect(fixture.backend.createdSessions[0].teardownCount == 1)
        #expect(fixture.backend.createdSessions[1].requestedBufferSize == .frames64)

        // Switching to the 1-ch mic reconciles out-of-range channel routing back to Ch 1 Mono and switches live.
        fixture.viewModel.selectInputDevice(uid: monoMic.uid)
        #expect(fixture.viewModel.selectedInputDevice == monoMic)
        #expect(fixture.viewModel.channelRouting == .ch1Mono)
        #expect(fixture.backend.createdSessions.count == 3)
        #expect(fixture.backend.createdSessions[2].inputDevice.uid == monoMic.uid)

        // Buffer size change failure rolls back to previous preset and surfaces the error cleanly.
        fixture.backend.nextStartError = InputMonitorError.ioStartFailed(status: -50)
        fixture.viewModel.selectBufferSize(.frames512)
        #expect(!fixture.viewModel.isRunning)
        #expect(fixture.viewModel.bufferSize == .frames64)
        #expect(fixture.viewModel.errorMessage != nil)
        #expect(fixture.viewModel.errorRecoverySuggestion != nil)
        #expect(!persistedSnapshots.isEmpty)

        fixture.viewModel.shutdown()
    }

    @Test("Handles microphone permission request, denial guidance, settings deep-link, and cancellation safety")
    func microphonePermissionWorkflowAndGuidance() async {
        let usbInterface = makeDevice(
            id: 101,
            uid: "usb-1",
            name: "USB Audio",
            channels: 2,
            transportType: .usb,
            isDefault: true
        )

        // 1. Undetermined -> denied expands card and shows inline guidance without starting audio.
        let deniedFixture = makeFixture(
            devices: [usbInterface],
            permissionStatus: .notDetermined,
            requestResult: .denied
        )
        #expect(!deniedFixture.viewModel.isExpanded)
        #expect(!deniedFixture.viewModel.shouldShowPermissionGuidance)

        await deniedFixture.viewModel.startMonitoringAsync()
        #expect(deniedFixture.permissionChecker.requestCount == 1)
        #expect(deniedFixture.viewModel.microphonePermissionStatus == .denied)
        #expect(deniedFixture.viewModel.shouldShowPermissionGuidance)
        #expect(deniedFixture.viewModel.isExpanded)
        #expect(!deniedFixture.viewModel.isRunning)
        #expect(deniedFixture.backend.createdSessions.isEmpty)

        // Opening System Settings succeeds when opener returns true, and reports recovery guidance on failure.
        #expect(deniedFixture.viewModel.openMicrophoneSettings())
        #expect(deniedFixture.openedURLs.value.count == 1)
        #expect(
            deniedFixture.openedURLs.value.first?.absoluteString
                == AVFoundationMicrophonePermissionChecker.microphonePrivacySettingsURLString
        )

        deniedFixture.urlOpenResult.value = false
        #expect(!deniedFixture.viewModel.openMicrophoneSettings())
        #expect(deniedFixture.viewModel.errorMessage != nil)

        // Granting permission externally and returning active allows retry to start monitoring.
        deniedFixture.permissionChecker.status = .authorized
        deniedFixture.viewModel.handleApplicationDidBecomeActive()
        #expect(!deniedFixture.viewModel.shouldShowPermissionGuidance)

        await deniedFixture.viewModel.startMonitoringAsync()
        #expect(deniedFixture.viewModel.isRunning)
        #expect(deniedFixture.backend.createdSessions.count == 1)
        deniedFixture.viewModel.shutdown()

        // 2. Restricted status immediately shows guidance without prompting.
        let restrictedFixture = makeFixture(
            devices: [usbInterface],
            permissionStatus: .restricted,
            requestResult: .restricted
        )
        await restrictedFixture.viewModel.startMonitoringAsync()
        #expect(restrictedFixture.permissionChecker.requestCount == 0)
        #expect(restrictedFixture.viewModel.shouldShowPermissionGuidance)
        #expect(restrictedFixture.viewModel.isExpanded)
        #expect(!restrictedFixture.viewModel.isRunning)

        // 3. Undetermined -> authorized starts monitoring automatically.
        let grantFixture = makeFixture(
            devices: [usbInterface],
            permissionStatus: .notDetermined,
            requestResult: .authorized
        )
        await grantFixture.viewModel.startMonitoringAsync()
        #expect(grantFixture.permissionChecker.requestCount == 1)
        #expect(grantFixture.viewModel.isRunning)
        grantFixture.viewModel.shutdown()

        // 4. Stopping while permission request is in flight cancels auto-start even if later granted.
        let delayedPermission = SuspendedMicrophonePermissionChecker()
        let cancelFixture = makeFixture(
            devices: [usbInterface],
            customPermissionChecker: delayedPermission
        )
        let startTask = Task { @MainActor in
            await cancelFixture.viewModel.startMonitoringAsync()
        }
        await delayedPermission.waitUntilRequested()
        #expect(cancelFixture.viewModel.isRequestingPermission)

        cancelFixture.viewModel.stop()
        #expect(!cancelFixture.viewModel.isRequestingPermission)
        delayedPermission.complete(with: .authorized)
        await startTask.value

        #expect(!cancelFixture.viewModel.isRunning)
        #expect(cancelFixture.backend.createdSessions.isEmpty)
    }

    @Test("Polls level and latency only while running and window is visible")
    func windowVisibilityGatedPolling() async {
        let usbInterface = makeDevice(
            id: 101,
            uid: "usb-1",
            name: "USB Interface",
            channels: 2,
            transportType: .usb,
            isDefault: true
        )
        let fixture = makeFixture(devices: [usbInterface], permissionStatus: .authorized)
        fixture.backend.levelToReport = InputMonitorLevelSnapshot(
            leftPeak: 0.5,
            rightPeak: 0.4,
            leftRMS: 0.25,
            rightRMS: 0.2,
            isClipping: false,
            frameCount: 128
        )
        fixture.backend.latencyToReport = InputMonitorLatencyMetrics(
            inputDeviceLatencySeconds: 0.002,
            audioIOBufferLatencySeconds: 0.0053,
            outputDeviceLatencySeconds: 0.0011,
            sampleRate: 48_000,
            ioBufferFrameSize: 128,
            isAggregateDevice: false,
            isMeasured: true
        )

        #expect(!fixture.viewModel.isLevelPollingTimerActive)
        #expect(!fixture.viewModel.isLatencyPollingTimerActive)

        await fixture.viewModel.startMonitoringAsync()
        #expect(fixture.viewModel.isRunning)
        #expect(fixture.viewModel.isLevelPollingTimerActive)
        #expect(fixture.viewModel.isLatencyPollingTimerActive)
        #expect(fixture.viewModel.levelSnapshot.peak == 0.5)
        #expect(fixture.viewModel.compactLatencyText == "8.4 ms")

        // Hiding the window pauses both timers without stopping audio monitoring.
        fixture.viewModel.setWindowVisible(false)
        #expect(fixture.viewModel.isRunning)
        #expect(!fixture.viewModel.isLevelPollingTimerActive)
        #expect(!fixture.viewModel.isLatencyPollingTimerActive)
        #expect(fixture.viewModel.effectiveLatencyMetrics != nil)

        // Updating live level while hidden is picked up immediately when window becomes visible again.
        fixture.backend.createdSessions[0].currentLevelSnapshot = InputMonitorLevelSnapshot(
            leftPeak: 1.02,
            rightPeak: 0.8,
            leftRMS: 0.6,
            rightRMS: 0.5,
            isClipping: true,
            frameCount: 128
        )
        fixture.viewModel.setWindowVisible(true)
        #expect(fixture.viewModel.isLevelPollingTimerActive)
        #expect(fixture.viewModel.isLatencyPollingTimerActive)
        #expect(fixture.viewModel.levelSnapshot.isClipping)

        // Stopping clears telemetry and stops polling timers.
        fixture.viewModel.stop()
        #expect(!fixture.viewModel.isLevelPollingTimerActive)
        #expect(!fixture.viewModel.isLatencyPollingTimerActive)
        #expect(fixture.viewModel.levelSnapshot == .silent)
        #expect(fixture.viewModel.latencyMetrics == nil)
        #expect(fixture.viewModel.compactLatencyText == nil)
    }

    @Test("Input disconnection stops safely, falls back to remaining device, and reconciles routing")
    func deviceDisconnectionFallbackAndReconfigurationEvents() async {
        let usbInterface = makeDevice(
            id: 201,
            uid: "usb-interface",
            name: "USB Interface",
            channels: 2,
            transportType: .usb,
            isDefault: false
        )
        let builtInMic = makeDevice(
            id: 101,
            uid: "built-in-mic",
            name: "MacBook Pro Microphone",
            channels: 1,
            transportType: .builtIn,
            isDefault: true
        )
        let usbHeadphones = AudioOutputDevice(
            id: 301,
            uid: "usb-headphones",
            name: "USB Headphones",
            sampleRate: 48_000,
            transportType: .usb
        )
        let builtInSpeakers = AudioOutputDevice(
            id: 302,
            uid: "built-in-speakers",
            name: "MacBook Pro Speakers",
            sampleRate: 48_000,
            transportType: .builtIn
        )

        let fixture = makeFixture(
            devices: [builtInMic, usbInterface],
            outputDevice: usbHeadphones,
            permissionStatus: .authorized
        )
        fixture.viewModel.startObservingDevices()
        fixture.viewModel.selectInputDevice(uid: usbInterface.uid)
        fixture.viewModel.selectChannelRouting(.ch1And2Stereo)
        await fixture.viewModel.startMonitoringAsync()
        #expect(fixture.viewModel.isRunning)
        #expect(!fixture.viewModel.hasFeedbackRisk)

        // Reconfiguration to built-in speakers updates output device and status notice.
        fixture.viewModel.handleEngineEvent(
            .reconfigured(
                reason: .defaultOutputDeviceChanged,
                inputDevice: usbInterface,
                outputDevice: builtInSpeakers,
                isAggregateDevice: true
            )
        )
        fixture.viewModel.handleEngineEvent(
            .stateChanged(
                .running(
                    inputDevice: usbInterface,
                    outputDevice: builtInSpeakers,
                    bufferSize: .frames128
                )
            )
        )
        #expect(fixture.viewModel.effectiveOutputDevice == builtInSpeakers)
        #expect(fixture.viewModel.statusNotice?.contains("MacBook Pro Speakers") == true)
        // USB input + built-in speakers does not flag built-in mic feedback risk.
        #expect(!fixture.viewModel.hasFeedbackRisk)

        // Simulate active USB input device unplugged: engine stops and catalog now has only built-in mic.
        fixture.catalog.devices = [builtInMic]
        fixture.outputDeviceBox.value = builtInSpeakers
        fixture.engine.stop()
        fixture.viewModel.handleEngineEvent(.inputDeviceDisconnected(usbInterface))

        #expect(!fixture.viewModel.isRunning)
        #expect(fixture.viewModel.statusNotice?.contains("USB Interface") == true)
        #expect(fixture.viewModel.selectedInputDeviceUID == builtInMic.uid)
        #expect(fixture.viewModel.selectedInputDevice == builtInMic)
        #expect(fixture.viewModel.channelRouting == .ch1Mono)
        // Built-in mic + built-in speakers now triggers feedback risk warning.
        #expect(fixture.viewModel.hasFeedbackRisk)

        // Explicit output selection reconfiguration and fallback to system default update notices cleanly.
        fixture.viewModel.handleEngineEvent(
            .reconfigured(
                reason: .outputDeviceSelectionChanged,
                inputDevice: builtInMic,
                outputDevice: usbHeadphones,
                isAggregateDevice: true
            )
        )
        #expect(fixture.viewModel.statusNotice?.contains("USB Headphones") == true)

        PhaslitL10n.withLanguage(.en) {
            fixture.viewModel.handleEngineEvent(
                .outputDeviceFallbackToSystemDefault(
                    unavailableDeviceUID: usbHeadphones.uid,
                    fallbackDevice: builtInSpeakers
                )
            )
            #expect(fixture.viewModel.currentOutputDevice == builtInSpeakers)
            #expect(fixture.viewModel.statusNotice?.contains("System Default") == true)
            #expect(fixture.viewModel.statusNotice?.contains("MacBook Pro Speakers") == true)

            // Disconnect reconfigured -> fallback -> stateChanged(.running) preserves fallback notice.
            fixture.viewModel.handleEngineEvent(
                .reconfigured(
                    reason: .outputDeviceDisconnected,
                    inputDevice: builtInMic,
                    outputDevice: builtInSpeakers,
                    isAggregateDevice: true
                )
            )
            fixture.viewModel.handleEngineEvent(
                .outputDeviceFallbackToSystemDefault(
                    unavailableDeviceUID: usbHeadphones.uid,
                    fallbackDevice: builtInSpeakers
                )
            )
            fixture.viewModel.handleEngineEvent(
                .stateChanged(
                    .running(
                        inputDevice: builtInMic,
                        outputDevice: builtInSpeakers,
                        bufferSize: .frames128
                    )
                )
            )
            #expect(fixture.viewModel.currentOutputDevice == builtInSpeakers)
            #expect(fixture.viewModel.statusNotice?.contains("System Default") == true)
            #expect(fixture.viewModel.statusNotice?.contains("MacBook Pro Speakers") == true)
        }

        // Reconfiguration failure clears telemetry and shows error message.
        fixture.viewModel.handleEngineEvent(
            .reconfigurationFailed(
                reason: .outputDeviceDisconnected,
                error: .noDefaultOutputDevice
            )
        )
        #expect(fixture.viewModel.errorMessage != nil)
        #expect(fixture.viewModel.statusNotice == nil)

        fixture.viewModel.shutdown()
        #expect(fixture.observerFactory.stopCount == 1)
    }

    @Test("PhaslitViewModel bridges persistence, visibility, active lifecycle, SuddenTerminationGuard, and shutdown")
    func phaslitViewModelIntegration() async {
        let usbInterface = makeDevice(
            id: 201,
            uid: "usb-guitar",
            name: "Guitar Interface",
            channels: 2,
            transportType: .usb,
            isDefault: true
        )
        let settingsStore = InMemorySettingsStore()
        let suddenTermination = MockInputMonitorSuddenTerminationController()
        let monitorFixture = makeFixture(
            devices: [usbInterface],
            permissionStatus: .authorized
        )

        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: MockIntegrationPassthroughBackend()),
            parameterStore: SpatialParameterStore(),
            settingsStore: settingsStore,
            restorePersistedParameters: true,
            processFetcher: { [] },
            observerStarter: { _ in {} },
            suddenTerminationController: suddenTermination,
            inputMonitor: monitorFixture.viewModel
        )

        viewModel.startObservingProcesses()
        #expect(monitorFixture.observerFactory.startCount == 1)
        #expect(viewModel.inputMonitor.inputDevices == [usbInterface])

        // Adjusting input monitor settings persists into PersistedAppSettings.
        viewModel.inputMonitor.selectInputDevice(uid: usbInterface.uid)
        viewModel.inputMonitor.selectChannelRouting(.ch1And2Stereo)
        viewModel.inputMonitor.setGain(0.75)
        viewModel.inputMonitor.selectBufferSize(.frames256)
        viewModel.inputMonitor.isExpanded = true

        let persisted = settingsStore.load().inputMonitor
        #expect(persisted.selectedInputDeviceUID == usbInterface.uid)
        #expect(persisted.channelRouting == .ch1And2Stereo)
        #expect(abs(persisted.gain - 0.75) < 1e-5)
        #expect(persisted.bufferSize == .frames256)
        #expect(persisted.isExpanded)

        // Starting input monitor while live capture is stopped still activates SuddenTerminationGuard.
        await viewModel.inputMonitor.startMonitoringAsync()
        #expect(viewModel.inputMonitor.isRunning)
        #expect(suddenTermination.disableCount == 1)
        #expect(suddenTermination.enableCount == 0)

        // Window visibility propagates to input monitor polling timers.
        viewModel.setWindowVisible(false)
        #expect(!viewModel.inputMonitor.isLevelPollingTimerActive)
        #expect(!viewModel.inputMonitor.isLatencyPollingTimerActive)
        viewModel.setWindowVisible(true)
        #expect(viewModel.inputMonitor.isLevelPollingTimerActive)
        #expect(viewModel.inputMonitor.isLatencyPollingTimerActive)

        // Application becoming active refreshes input devices and permission status.
        let secondDevice = makeDevice(
            id: 202,
            uid: "usb-second",
            name: "Second Interface",
            channels: 2,
            transportType: .usb,
            isDefault: false
        )
        monitorFixture.catalog.devices = [usbInterface, secondDevice]
        viewModel.handleApplicationDidBecomeActive()
        #expect(viewModel.inputMonitor.inputDevices.count == 2)

        // Shutdown synchronously tears down the input monitor session, stops observers, and restores sudden termination.
        viewModel.shutdown()
        #expect(!viewModel.inputMonitor.isRunning)
        #expect(!viewModel.inputMonitor.isLevelPollingTimerActive)
        #expect(!viewModel.inputMonitor.isLatencyPollingTimerActive)
        #expect(monitorFixture.backend.createdSessions.count == 1)
        #expect(monitorFixture.backend.createdSessions[0].teardownCount == 1)
        #expect(monitorFixture.observerFactory.stopCount == 1)
        #expect(suddenTermination.disableCount == 1)
        #expect(suddenTermination.enableCount == 1)
    }

    @Test("Level meter math and input monitor latency formatting handle edge cases deterministically")
    func levelMeterMathAndFormattingHelpers() {
        #expect(InputMonitorLevelMeterMath.normalizedLevel(linear: 0) == 0)
        #expect(InputMonitorLevelMeterMath.normalizedLevel(linear: -1) == 0)
        #expect(InputMonitorLevelMeterMath.normalizedLevel(linear: .nan) == 0)
        #expect(InputMonitorLevelMeterMath.normalizedLevel(linear: 1.0) == 1.0)
        #expect(InputMonitorLevelMeterMath.normalizedLevel(linear: 2.0) == 1.0)
        let halfLinear = InputMonitorLevelMeterMath.normalizedLevel(linear: 0.5)
        #expect(halfLinear > 0.85 && halfLinear < 0.95)

        #expect(InputMonitorLevelMeterMath.formatPeakDecibels(.silent, isRunning: false) == "-∞ dB")
        #expect(InputMonitorLevelMeterMath.formatPeakDecibels(.silent, isRunning: true) == "-∞ dB")
        let clippingSnapshot = InputMonitorLevelSnapshot(
            leftPeak: 1.05,
            rightPeak: 0.5,
            leftRMS: 0.7,
            rightRMS: 0.4,
            isClipping: true,
            frameCount: 128
        )
        #expect(InputMonitorLevelMeterMath.formatPeakDecibels(clippingSnapshot, isRunning: true) == "0.0 dB")

        let metrics = InputMonitorLatencyMetrics(
            inputDeviceLatencySeconds: 0.0022,
            audioIOBufferLatencySeconds: 0.0054,
            outputDeviceLatencySeconds: 0.0018,
            sampleRate: 48_000,
            ioBufferFrameSize: 128,
            isAggregateDevice: true,
            isMeasured: true
        )
        #expect(InputMonitorViewModel.formatCompactLatency(metrics) == "9.4 ms")
        PhaslitL10n.withLanguage(.en) {
            let breakdown = InputMonitorViewModel.formatLatencyBreakdown(metrics)
            #expect(breakdown.contains("9.4 ms"))
            #expect(breakdown.contains("Measured, 128 frames"))
            #expect(breakdown.contains("Private Aggregate"))
            #expect(breakdown.contains("48 kHz"))
        }
        PhaslitL10n.withLanguage(.ja) {
            let breakdown = InputMonitorViewModel.formatLatencyBreakdown(metrics)
            #expect(breakdown.contains("9.4 ms"))
            #expect(breakdown.contains("実測・128 frames"))
            #expect(breakdown.contains("集約デバイス"))
            #expect(breakdown.contains("48 kHz"))
        }
    }

    // MARK: - Helpers

    private struct MonitorFixture {
        let viewModel: InputMonitorViewModel
        let engine: InputMonitorAudioEngine
        let backend: MockInputMonitorBackend
        let permissionChecker: MutableMicrophonePermissionChecker
        let catalog: MutableInputDeviceCatalog
        let observerFactory: SpyInputDeviceObserverFactory
        let outputDeviceBox: LockedValueBox<AudioOutputDevice?>
        let openedURLs: LockedValueBox<[URL]>
        let urlOpenResult: LockedValueBox<Bool>
    }

    private func makeFixture(
        devices: [AudioInputDevice],
        outputDevice: AudioOutputDevice? = AudioOutputDevice(
            id: 50,
            uid: "usb-out",
            name: "USB Monitor",
            sampleRate: 48_000,
            transportType: .usb
        ),
        permissionStatus: MicrophonePermissionStatus = .authorized,
        requestResult: MicrophonePermissionStatus? = nil,
        customPermissionChecker: (any MicrophonePermissionChecking)? = nil,
        initialSettings: PersistedInputMonitorSettings = PersistedInputMonitorSettings()
    ) -> MonitorFixture {
        let outputBox = LockedValueBox<AudioOutputDevice?>(outputDevice)
        let backend = MockInputMonitorBackend(outputDeviceBox: outputBox)
        let mutablePermission = MutableMicrophonePermissionChecker(
            status: permissionStatus,
            requestResult: requestResult ?? permissionStatus
        )
        let catalog = MutableInputDeviceCatalog(devices: devices)
        let observerFactory = SpyInputDeviceObserverFactory()
        let openedURLs = LockedValueBox<[URL]>([])
        let urlOpenResult = LockedValueBox<Bool>(true)

        let engine = InputMonitorAudioEngine(
            backend: backend,
            permissionChecker: customPermissionChecker ?? mutablePermission,
            deviceCatalog: catalog,
            bufferSize: initialSettings.bufferSize,
            currentOutputDeviceProvider: { outputBox.value }
        )
        let viewModel = InputMonitorViewModel(
            engine: engine,
            deviceObserverFactory: observerFactory,
            outputDeviceProvider: { outputBox.value },
            urlOpener: { url in
                openedURLs.value.append(url)
                return urlOpenResult.value
            },
            initialSettings: initialSettings
        )
        return MonitorFixture(
            viewModel: viewModel,
            engine: engine,
            backend: backend,
            permissionChecker: mutablePermission,
            catalog: catalog,
            observerFactory: observerFactory,
            outputDeviceBox: outputBox,
            openedURLs: openedURLs,
            urlOpenResult: urlOpenResult
        )
    }

    private func makeDevice(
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

// MARK: - Test Doubles

private final class LockedValueBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T

    init(_ value: T) {
        self.storage = value
    }

    var value: T {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            storage = newValue
            lock.unlock()
        }
    }
}

private final class MutableMicrophonePermissionChecker: MicrophonePermissionChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var _status: MicrophonePermissionStatus
    private var _requestResult: MicrophonePermissionStatus
    private var _requestCount = 0

    init(status: MicrophonePermissionStatus, requestResult: MicrophonePermissionStatus) {
        self._status = status
        self._requestResult = requestResult
    }

    var status: MicrophonePermissionStatus {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _status
        }
        set {
            lock.lock()
            _status = newValue
            lock.unlock()
        }
    }

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _requestCount
    }

    var systemSettingsURL: URL? {
        URL(string: AVFoundationMicrophonePermissionChecker.microphonePrivacySettingsURLString)
    }

    func checkStatus() -> MicrophonePermissionStatus {
        status
    }

    func requestAccess() async -> MicrophonePermissionStatus {
        lock.withLock {
            _requestCount += 1
            let result = _requestResult
            _status = result
            return result
        }
    }
}

private final class SuspendedMicrophonePermissionChecker: MicrophonePermissionChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var _status: MicrophonePermissionStatus = .notDetermined
    private var hasRequested = false
    private var completedResult: MicrophonePermissionStatus?
    private var accessContinuation: CheckedContinuation<MicrophonePermissionStatus, Never>?
    private var requestedContinuation: CheckedContinuation<Void, Never>?

    var systemSettingsURL: URL? {
        URL(string: AVFoundationMicrophonePermissionChecker.microphonePrivacySettingsURLString)
    }

    func checkStatus() -> MicrophonePermissionStatus {
        lock.withLock { _status }
    }

    func waitUntilRequested() async {
        await withCheckedContinuation { cont in
            let alreadyRequested: Bool = lock.withLock {
                if hasRequested {
                    return true
                }
                requestedContinuation = cont
                return false
            }
            if alreadyRequested {
                cont.resume()
            }
        }
    }

    func requestAccess() async -> MicrophonePermissionStatus {
        await withCheckedContinuation { cont in
            let (immediateResult, waiter): (MicrophonePermissionStatus?, CheckedContinuation<Void, Never>?) =
                lock.withLock {
                    hasRequested = true
                    let waiter = requestedContinuation
                    requestedContinuation = nil
                    if let result = completedResult {
                        return (result, waiter)
                    }
                    accessContinuation = cont
                    return (nil, waiter)
                }
            waiter?.resume()
            if let immediateResult {
                cont.resume(returning: immediateResult)
            }
        }
    }

    func complete(with result: MicrophonePermissionStatus) {
        let cont: CheckedContinuation<MicrophonePermissionStatus, Never>? = lock.withLock {
            _status = result
            completedResult = result
            let pending = accessContinuation
            accessContinuation = nil
            return pending
        }
        cont?.resume(returning: result)
    }
}

private final class MutableInputDeviceCatalog: AudioInputDeviceCataloging, @unchecked Sendable {
    private let lock = NSLock()
    private var _devices: [AudioInputDevice]

    init(devices: [AudioInputDevice]) {
        self._devices = devices
    }

    var devices: [AudioInputDevice] {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _devices
        }
        set {
            lock.lock()
            _devices = newValue
            lock.unlock()
        }
    }

    func fetchInputDevices() throws -> [AudioInputDevice] {
        devices
    }

    func fetchDefaultInputDevice() throws -> AudioInputDevice? {
        let current = devices
        return current.first(where: \.isDefault) ?? current.first
    }
}

private final class SpyInputDeviceObserverFactory: AudioInputDeviceObserverFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var _startCount = 0
    private var _stopCount = 0
    private var handler: (@Sendable (AudioInputDeviceChangeEvent) -> Void)?

    var startCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _startCount
    }

    var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _stopCount
    }

    func makeObserver(
        onEvent: @escaping @Sendable (AudioInputDeviceChangeEvent) -> Void
    ) -> any AudioInputDeviceObserving {
        lock.lock()
        handler = onEvent
        lock.unlock()
        return SpyInputDeviceObserver(
            onStart: { [weak self] in
                self?.lock.lock()
                self?._startCount += 1
                self?.lock.unlock()
            },
            onStop: { [weak self] in
                self?.lock.lock()
                self?._stopCount += 1
                self?.lock.unlock()
            }
        )
    }
}

private final class SpyInputDeviceObserver: AudioInputDeviceObserving, @unchecked Sendable {
    private let onStart: @Sendable () -> Void
    private let onStop: @Sendable () -> Void

    init(onStart: @escaping @Sendable () -> Void, onStop: @escaping @Sendable () -> Void) {
        self.onStart = onStart
        self.onStop = onStop
    }

    func start() {
        onStart()
    }

    func stop() {
        onStop()
    }
}

private final class MockInputMonitorSession: InputMonitorSession, @unchecked Sendable {
    let inputDevice: AudioInputDevice
    let outputDevice: AudioOutputDevice
    let requestedBufferSize: InputMonitorBufferSize
    let actualBufferFrameSize: UInt32
    let isAggregateDevice: Bool

    private let lock = NSLock()
    private var _levelSnapshot: InputMonitorLevelSnapshot
    private var _latencyMetrics: InputMonitorLatencyMetrics?
    private var _teardownCount = 0

    init(
        inputDevice: AudioInputDevice,
        outputDevice: AudioOutputDevice,
        requestedBufferSize: InputMonitorBufferSize,
        levelSnapshot: InputMonitorLevelSnapshot,
        latencyMetrics: InputMonitorLatencyMetrics?
    ) {
        self.inputDevice = inputDevice
        self.outputDevice = outputDevice
        self.requestedBufferSize = requestedBufferSize
        self.actualBufferFrameSize = requestedBufferSize.rawValue
        self.isAggregateDevice = inputDevice.uid != outputDevice.uid
        self._levelSnapshot = levelSnapshot
        self._latencyMetrics = latencyMetrics
    }

    var currentLevelSnapshot: InputMonitorLevelSnapshot {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _levelSnapshot
        }
        set {
            lock.lock()
            _levelSnapshot = newValue
            lock.unlock()
        }
    }

    var levelSnapshot: InputMonitorLevelSnapshot {
        currentLevelSnapshot
    }

    var latencyMetrics: InputMonitorLatencyMetrics? {
        lock.lock()
        defer { lock.unlock() }
        return _latencyMetrics
    }

    var teardownCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _teardownCount
    }

    func teardown() {
        lock.lock()
        _teardownCount += 1
        lock.unlock()
    }
}

private final class MockInputMonitorBackend: InputMonitorBackend, @unchecked Sendable {
    private let lock = NSLock()
    private let outputDeviceBox: LockedValueBox<AudioOutputDevice?>
    private var _createdSessions: [MockInputMonitorSession] = []
    private var _nextStartError: (any Error)?
    private var _levelToReport: InputMonitorLevelSnapshot = .silent
    private var _latencyToReport: InputMonitorLatencyMetrics?

    init(outputDeviceBox: LockedValueBox<AudioOutputDevice?>) {
        self.outputDeviceBox = outputDeviceBox
    }

    var createdSessions: [MockInputMonitorSession] {
        lock.lock()
        defer { lock.unlock() }
        return _createdSessions
    }

    var nextStartError: (any Error)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _nextStartError
        }
        set {
            lock.lock()
            _nextStartError = newValue
            lock.unlock()
        }
    }

    var levelToReport: InputMonitorLevelSnapshot {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _levelToReport
        }
        set {
            lock.lock()
            _levelToReport = newValue
            lock.unlock()
        }
    }

    var latencyToReport: InputMonitorLatencyMetrics? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _latencyToReport
        }
        set {
            lock.lock()
            _latencyToReport = newValue
            lock.unlock()
        }
    }

    func startSession(
        inputDevice: AudioInputDevice,
        bufferSize: InputMonitorBufferSize,
        controlStore: InputMonitorControlStore
    ) throws -> any InputMonitorSession {
        lock.lock()
        let error = _nextStartError
        _nextStartError = nil
        let level = _levelToReport
        let latency = _latencyToReport
        lock.unlock()

        if let error {
            throw error
        }

        let output =
            outputDeviceBox.value
            ?? AudioOutputDevice(
                id: 99,
                uid: "default-output",
                name: "Default Output",
                sampleRate: 48_000,
                transportType: .usb
            )

        let session = MockInputMonitorSession(
            inputDevice: inputDevice,
            outputDevice: output,
            requestedBufferSize: bufferSize,
            levelSnapshot: level,
            latencyMetrics: latency
        )
        lock.lock()
        _createdSessions.append(session)
        lock.unlock()
        return session
    }
}

private final class MockIntegrationPassthroughSession: AudioPassthroughSession, @unchecked Sendable {
    let outputDevice = AudioOutputDevice(
        id: 1,
        uid: "integration-out",
        name: "Integration Out",
        sampleRate: 48_000,
        transportType: .usb
    )
    func teardown() {}
}

private final class MockIntegrationPassthroughBackend: AudioPassthroughBackend, @unchecked Sendable {
    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
        MockIntegrationPassthroughSession()
    }
}

private final class MockInputMonitorSuddenTerminationController: SuddenTerminationControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var _disableCount = 0
    private var _enableCount = 0

    var disableCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _disableCount
    }

    var enableCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _enableCount
    }

    func disableSuddenTermination() {
        lock.lock()
        _disableCount += 1
        lock.unlock()
    }

    func enableSuddenTermination() {
        lock.lock()
        _enableCount += 1
        lock.unlock()
    }
}
